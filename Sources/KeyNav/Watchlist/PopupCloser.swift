import WebKit

/// JavaScript injected into the TradingView page that closes in-page popups (dialogs, toasts,
/// cookie banners, overlay iframes) that appear on their own. Popups that show up within
/// `GRACE` ms of a click, key press or scroll are taken to be user-opened and left alone, and so
/// are login forms and price-alert popups. `window.__knAutoClose` turns it on and off at runtime.
enum PopupCloser {
    static let messageName = "keynav"

    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    static func setEnabledJS(_ on: Bool) -> String { "window.__knAutoClose = \(on);" }

    private static let source = #"""
    (() => {
      if (!/(^|\.)tradingview\.com$/.test(location.hostname)) return;
      if (window.__knInstalled) return;
      window.__knInstalled = true;
      if (window.__knAutoClose === undefined) window.__knAutoClose = true;

      const GRACE = 2000;
      let lastInput = 0;
      for (const t of ['pointerdown', 'mousedown', 'keydown', 'wheel', 'touchstart'])
        addEventListener(t, () => { lastInput = Date.now(); }, true);

      // Popups that say what they are.
      const SEL = '[role="dialog"],[role="alertdialog"],[data-dialog-name],' +
                  '[class*="toast" i],[data-name*="toast" i],[class*="cookie" i],[id*="cookie" i]';
      const CLOSE = '[data-name="close"],[data-name*="close-button"],[data-qa-id*="close"],' +
                    '[aria-label*="close" i],[title*="close" i],' +
                    'button[class*="close" i],[class*="closeButton" i],[class*="close-button" i]';
      const clicked = new WeakSet();
      // Nodes added within GRACE of a click/key/scroll belong to the user (menus, symbol search...).
      let owned = [];
      const isOwned = el => owned.some(n => n === el || el.contains(n) || n.contains(el));

      const report = msg => { try { webkit.messageHandlers.keynav.postMessage(msg); } catch (e) {} };
      const describe = el => {
        const tag = el.outerHTML.slice(0, el.outerHTML.indexOf('>') + 1);
        return tag.slice(0, 200) + ' "' + (el.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 60) + '"';
      };
      const rect = el => el.getBoundingClientRect();
      const visible = el => {
        const r = rect(el), cs = getComputedStyle(el);
        return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none' && cs.opacity !== '0';
      };
      const isProtected = el =>
        el.querySelector('input[type="password"],input[type="email"],input[name="username"]') ||
        /sign[\s-]?in|log[\s-]?in|sign[\s-]?up|alert/i.test(el.getAttribute('data-dialog-name') || '') ||
        /alert (on|triggered|fired)|session (disconnected|ended)|disconnected/i.test((el.innerText || '').slice(0, 300));

      // Never touch the chart or the layout panels.
      const LAYOUT = '[data-qa-id*="chart"],[class*="chart-container"],[class*="chart-page"],[class*="layout__area"]';
      // A chart is a big canvas; promos may animate a small one, so only big canvases count.
      const hasChartCanvas = el => [...el.querySelectorAll('canvas')].some(c => {
        const r = rect(c);
        return r.width > innerWidth * 0.5 || r.height > innerHeight * 0.5;
      });
      const isLayout = el => el.matches(LAYOUT) || el.closest(LAYOUT) || hasChartCanvas(el);
      /// True if the box is in a fixed-position layer or a high z-index layer, i.e. drawn over the page.
      const onOverlayLayer = el => {
        for (let n = el; n && n !== document.body; n = n.parentElement) {
          const cs = getComputedStyle(n);
          if (cs.position === 'fixed' || parseInt(cs.zIndex, 10) >= 100) return true;
        }
        return false;
      };

      /// A small clickable thing near the box's top-right corner: the usual ✕.
      const cornerButton = box => {
        const b = rect(box);
        for (const c of box.querySelectorAll('button,[role="button"],svg')) {
          const r = rect(c);
          if (r.width === 0 || r.width > 64 || r.height > 64) continue;
          if (b.right - r.right < 70 && r.top - b.top < 70) return c.closest('button,[role="button"]') || c;
        }
        return null;
      };

      /// Closes `el` with its close button; `mayHide` also allows hiding it when there is none.
      const skipped = new WeakSet();
      const skip = (el, why, reason) => {
        if (skipped.has(el)) return;
        skipped.add(el);
        report(why + ': left alone (' + reason + ') ' + describe(el));
      };
      const close = (el, why, mayHide = true) => {
        if (!visible(el)) return;
        if (isOwned(el)) return skip(el, why, 'opened by you');
        if (isLayout(el)) return skip(el, why, 'part of the layout');
        if (isProtected(el)) return skip(el, why, 'login or alert');
        let btn = el.querySelector(CLOSE);
        if (btn && !visible(btn)) btn = null;
        btn = btn || cornerButton(el);
        if (btn && !clicked.has(btn)) {
          clicked.add(btn);
          btn.click();
          btn.dispatchEvent(new MouseEvent('click', { bubbles: true }));  // SVGs have no .click() on some elements
          report(why + ': clicked close on ' + describe(el));
          // If clicking didn't remove it, hide it on the next scan.
          if (mayHide) setTimeout(() => { if (visible(el)) { el.style.setProperty('display', 'none', 'important'); report('hid ' + describe(el)); } }, 800);
          return;
        }
        if (btn || !mayHide) return;  // already clicked, or only clicking is allowed
        el.style.setProperty('display', 'none', 'important');
        report(why + ': hid ' + describe(el));
      };

      /// Boxes floating over the middle of the page without touching its edges (promos, modals).
      /// Panels of the TradingView layout always touch an edge, so they never qualify.
      const floatingBoxes = () => {
        const vw = innerWidth, vh = innerHeight, out = [];
        for (const el of document.body.querySelectorAll('div,section,aside,iframe')) {
          // Cheap geometry first; computed style only for the few boxes that pass.
          const r = rect(el);
          if (r.width < 300 || r.height < 200) continue;
          // Well clear of every edge: TradingView's toolbars and panels sit within ~60 px of one.
          if (r.left < 80 || r.top < 80 || vw - r.right < 80 || vh - r.bottom < 80) continue;
          const cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
          if (Math.abs(cx - vw / 2) > vw * 0.2 || Math.abs(cy - vh / 2) > vh * 0.25) continue;
          if (out.some(o => o.contains(el))) continue;
          // Drawn over the page: it, or a layer it sits in, is fixed or high in the stack.
          if (isLayout(el) || !onOverlayLayer(el)) continue;
          // Must be what's actually visible at its center.
          const top = document.elementFromPoint(cx, cy);
          if (!(top && el.contains(top))) continue;
          out.push(el);
        }
        return out;
      };

      let pending = null, lastFloatingScan = 0;
      const scan = () => {
        if (!window.__knAutoClose || document.hidden) return;
        owned = owned.filter(n => n.isConnected);
        for (const el of document.querySelectorAll(SEL)) {
          if (el.parentElement && el.parentElement.closest(SEL)) continue;
          // Containers like toast layers: handle each child separately.
          const items = el.children.length > 1 && !el.querySelector(':scope > button') ? [...el.children] : [el];
          // Toasts: click their close button only; never hide a toast area wholesale.
          const isToast = /toast/i.test(String(el.className)) || /toast/i.test(el.getAttribute('data-name') || '');
          items.forEach(i => close(i, 'tagged', !isToast));
        }
        // The floating-box search walks the whole page, so at most once a second.
        if (Date.now() - lastFloatingScan > 1000) {
          lastFloatingScan = Date.now();
          floatingBoxes().forEach(b => close(b, 'floating'));
        } else {
          schedule(1050);
        }
      };

      // Price ticks mutate the page constantly, so scan at most every 300 ms.
      const schedule = (ms = 300) => {
        if (pending) return;
        pending = setTimeout(() => { pending = null; scan(); }, ms);
      };
      new MutationObserver(records => {
        if (Date.now() - lastInput < GRACE)
          for (const rec of records) for (const n of rec.addedNodes) if (n.nodeType === 1) owned.push(n);
        schedule();
      }).observe(document.documentElement, { childList: true, subtree: true });
      document.addEventListener('visibilitychange', () => schedule());
      schedule();
    })();
    """#
}
