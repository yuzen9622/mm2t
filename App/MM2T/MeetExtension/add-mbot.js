(() => {
  const host = document.createElement('div');
  const root = host.attachShadow({ mode: 'closed' });
  const style = document.createElement('style');
  style.textContent = `
    :host { all: initial !important; position: fixed !important; left: 20px !important;
      bottom: 88px !important; z-index: 1000 !important; }
    a { display: inline-flex; align-items: center; gap: 9px; padding: 0 16px;
      min-height: 44px; color: #fff; background: #202124; text-decoration: none;
      border: 1px solid #66686c; border-radius: 22px; font: 500 14px/1.35 system-ui;
      box-shadow: 0 2px 10px #0003; transition: background .16s, transform .16s; }
    a::before { content: '+'; color: #ffa467; font-size: 22px; }
    a:hover { background: #383a3d; transform: translateY(-2px); }
    a:active { transform: scale(.97); }
    a:focus-visible { outline: 3px solid #ffa467; outline-offset: 3px; }
    @media (max-width: 600px) { :host { left: 10px !important; bottom: 104px !important; } }
    @media (prefers-reduced-motion: reduce) { a { transition: none; } a:hover,a:active { transform: none; } }
  `;
  const link = document.createElement('a');
  link.textContent = 'Add the Mbot';
  link.title = 'Open mm2t to confirm recording';
  link.referrerPolicy = 'no-referrer';
  root.append(style, link);
  function meeting() {
    return /^\/([a-z]{3}-[a-z]{4}-[a-z]{3})\/?$/.exec(location.pathname)?.[1];
  }
  function update() {
    const code = meeting();
    if (!code || !document.body) { host.remove(); return; }
    link.href = 'mm2t://mbot/meet/' + code;
    if (!host.isConnected) document.body.append(host);
  }
  link.addEventListener('click', event => {
    if (!event.isTrusted || !meeting() || link.href !== 'mm2t://mbot/meet/' + meeting()) event.preventDefault();
  });
  update();
  window.addEventListener('pageshow', update);
  window.addEventListener('popstate', update);
  // Meet changes rooms without necessarily reloading the document.
  setInterval(update, 1500);
})();
