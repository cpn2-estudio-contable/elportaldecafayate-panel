/* Asistente IA del tablero · CPN² · El Portal de Cafayate
 * Uso en panel.html (antes de </body>):
 *   <script src="asistente.js" charset="utf-8" defer></script>
 * Período a analizar (opcional, por defecto el del tablero): definí antes del script
 *   window.CPN2_PERIODO = { anio: 2026, mes: 9 };   o una función window.cpn2Periodo = () => ({ anio, mes })
 * La clave de la IA NUNCA pasa por acá: el navegador sólo habla con nuestra API usando el token de sesión.
 */
(() => {
  if (window.__cpn2Asistente) return; window.__cpn2Asistente = true;
  const API = (location.hostname === 'localhost' || location.hostname === '127.0.0.1')
    ? 'http://localhost:8787' : 'https://api.elportaldecafayate.com.ar';
  const CLAVE_HIST = 'cpn2_asistente_hist';
  const SUGERENCIAS = [
    'Explicame qué muestra cada panel',
    'Hacé un análisis financiero del mes',
    '¿Qué alertas ves en la caja semanal?',
    '¿Cómo venimos contra el presupuesto?',
    '¿Cuánto pesa la compra de combustible?',
    '¿Qué significa la cobertura por fuente?',
  ];
  let hist = []; try { hist = JSON.parse(sessionStorage.getItem(CLAVE_HIST) || '[]'); } catch {}
  let enviando = false;

  const css = `
  .ia-fab{position:fixed;right:20px;bottom:20px;z-index:9998;border:0;border-radius:999px;padding:12px 18px;cursor:pointer;
    background:#5b4ee6;color:#fff;font:600 14px Inter,system-ui,sans-serif;box-shadow:0 8px 24px rgba(91,78,230,.35);display:flex;gap:8px;align-items:center}
  .ia-fab:hover{filter:brightness(1.07)}
  .ia-box{position:fixed;right:20px;bottom:76px;z-index:9999;width:min(440px,calc(100vw - 24px));height:min(640px,calc(100vh - 100px));
    background:#fff;border:1px solid #e8e9ee;border-radius:16px;box-shadow:0 18px 50px rgba(17,19,34,.18);display:none;flex-direction:column;
    font:13.5px/1.5 Inter,system-ui,sans-serif;color:#111322;overflow:hidden}
  .ia-box.on{display:flex}
  .ia-hd{padding:12px 14px;background:linear-gradient(135deg,#7c6ff0,#5b4ee6);color:#fff;display:flex;align-items:center;gap:8px}
  .ia-hd b{flex:1;font-size:14px}.ia-hd small{display:block;font-weight:400;opacity:.85;font-size:11px}
  .ia-hd button{background:rgba(255,255,255,.15);border:0;color:#fff;border-radius:8px;padding:5px 8px;cursor:pointer;font:inherit;font-size:12px}
  .ia-msgs{flex:1;overflow-y:auto;padding:14px;display:flex;flex-direction:column;gap:10px;background:#f7f7fb}
  .ia-m{max-width:92%;padding:9px 12px;border-radius:12px;word-wrap:break-word}
  .ia-m.u{align-self:flex-end;background:#5b4ee6;color:#fff;border-bottom-right-radius:4px;white-space:pre-wrap}
  .ia-m.a{align-self:flex-start;background:#fff;border:1px solid #e8e9ee;border-bottom-left-radius:4px}
  .ia-m.e{align-self:flex-start;background:#fdecec;color:#c62828}
  .ia-m.a h4{margin:8px 0 4px;font-size:13.5px}.ia-m.a p{margin:4px 0}.ia-m.a ul,.ia-m.a ol{margin:4px 0;padding-left:20px}
  .ia-m.a table{border-collapse:collapse;margin:6px 0;font-size:12px;width:100%}
  .ia-m.a td,.ia-m.a th{border:1px solid #e8e9ee;padding:3px 6px;text-align:left}.ia-m.a th{background:#f1f0ff}
  .ia-sug{display:flex;flex-wrap:wrap;gap:6px;padding:0 14px 10px;background:#f7f7fb}
  .ia-sug button{border:1px solid #d9d5ff;background:#f1f0ff;color:#5b4ee6;border-radius:999px;padding:5px 10px;cursor:pointer;font:inherit;font-size:12px}
  .ia-in{display:flex;gap:8px;padding:10px;border-top:1px solid #e8e9ee;background:#fff}
  .ia-in textarea{flex:1;resize:none;border:1px solid #e8e9ee;border-radius:10px;padding:9px 10px;font:inherit;max-height:120px;outline:0}
  .ia-box button:focus-visible,.ia-fab:focus-visible{outline:2px solid #5b4ee6;outline-offset:2px}
  .ia-pie a{color:inherit}
  .ia-in textarea:focus{border-color:#5b4ee6;box-shadow:0 0 0 3px #ece9ff}
  .ia-in button{border:0;background:#5b4ee6;color:#fff;border-radius:10px;padding:0 14px;cursor:pointer;font:inherit;font-weight:600}
  .ia-in button:disabled{opacity:.5;cursor:wait}
  .ia-pie{font-size:10.5px;color:#5b6170;text-align:center;padding:0 10px 8px;background:#fff}
  .ia-dots span{display:inline-block;width:6px;height:6px;margin:0 2px;border-radius:50%;background:#5b6170;animation:iab 1s infinite}
  .ia-dots span:nth-child(2){animation-delay:.15s}.ia-dots span:nth-child(3){animation-delay:.3s}
  @keyframes iab{0%,80%,100%{opacity:.25}40%{opacity:1}}`;
  document.head.appendChild(Object.assign(document.createElement('style'), { textContent: css }));

  const box = document.createElement('div');
  box.className = 'ia-box'; box.setAttribute('role', 'dialog'); box.setAttribute('aria-label', 'Asistente financiero');
  box.innerHTML = `<div class="ia-hd"><b>Asistente financiero<small>Explica los paneles y analiza tus números</small></b>
      <button type="button" data-x="nuevo" title="Empezar una conversación nueva">Nueva</button>
      <button type="button" data-x="cerrar" aria-label="Cerrar">✕</button></div>
    <div class="ia-msgs"></div><div class="ia-sug"></div>
    <form class="ia-in"><textarea rows="1" maxlength="2000" aria-label="Pregunta para el asistente" placeholder="Preguntá sobre tus números…"></textarea><button>Enviar</button></form>
    <div class="ia-pie">Respuestas generadas con IA a partir de los datos del tablero. Ante dudas, consultá al estudio. <a href="privacidad.html" target="_blank" rel="noopener">Privacidad</a></div>`;
  const fab = Object.assign(document.createElement('button'), { className: 'ia-fab', type: 'button', innerHTML: '✦ Asistente IA' });
  document.body.append(box, fab);
  const msgs = box.querySelector('.ia-msgs'), sug = box.querySelector('.ia-sug'),
    form = box.querySelector('form'), ta = box.querySelector('textarea'), btn = form.querySelector('button');

  // ---- markdown mínimo y seguro: primero se escapa todo el HTML ----
  const esc = s => s.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const inl = s => s.replace(/\*\*(.+?)\*\*/g, '<b>$1</b>').replace(/(^|[^*])\*([^*\n]+)\*/g, '$1<i>$2</i>').replace(/`([^`]+)`/g, '<code>$1</code>');
  function md(t) {
    const L = esc(t).split('\n'), out = []; let lista = null;
    const cerrar = () => { if (lista) { out.push(`</${lista}>`); lista = null; } };
    for (let i = 0; i < L.length; i++) {
      const l = L[i];
      if (/^\s*\|.*\|\s*$/.test(l) && i + 1 < L.length && /^\s*\|[\s:|-]+\|\s*$/.test(L[i + 1])) {   // tabla
        cerrar(); const celdas = r => r.trim().replace(/^\||\|$/g, '').split('|').map(c => inl(c.trim()));
        let h = '<table><tr>' + celdas(l).map(c => `<th>${c}</th>`).join('') + '</tr>'; i += 2;
        while (i < L.length && /^\s*\|.*\|\s*$/.test(L[i])) h += '<tr>' + celdas(L[i++]).map(c => `<td>${c}</td>`).join('') + '</tr>';
        i--; out.push(h + '</table>'); continue;
      }
      let m;
      if ((m = l.match(/^#{1,4}\s+(.*)/))) { cerrar(); out.push(`<h4>${inl(m[1])}</h4>`); }
      else if ((m = l.match(/^\s*[-*•]\s+(.*)/))) { if (lista !== 'ul') { cerrar(); out.push('<ul>'); lista = 'ul'; } out.push(`<li>${inl(m[1])}</li>`); }
      else if ((m = l.match(/^\s*\d+[.)]\s+(.*)/))) { if (lista !== 'ol') { cerrar(); out.push('<ol>'); lista = 'ol'; } out.push(`<li>${inl(m[1])}</li>`); }
      else if (!l.trim()) cerrar();
      else { cerrar(); out.push(`<p>${inl(l)}</p>`); }
    }
    cerrar(); return out.join('');
  }

  function burbuja(tipo, texto) {
    const d = document.createElement('div'); d.className = 'ia-m ' + tipo;
    if (tipo === 'a') d.innerHTML = md(texto); else d.textContent = texto;
    msgs.appendChild(d); msgs.scrollTop = msgs.scrollHeight; return d;
  }
  function pintar() {
    msgs.innerHTML = '';
    if (!hist.length) burbuja('a', '¡Hola! Soy el asistente financiero del tablero. Puedo **explicarte cada panel**, ' +
      '**analizar los números del mes** y marcarte **alertas**. ¿Por dónde empezamos?');
    hist.forEach(t => burbuja(t.rol === 'usuario' ? 'u' : 'a', t.texto));
    sug.innerHTML = ''; sug.style.display = hist.length ? 'none' : 'flex';
    SUGERENCIAS.forEach(s => { const b = Object.assign(document.createElement('button'), { type: 'button', textContent: s });
      b.onclick = () => preguntar(s); sug.appendChild(b); });
  }
  const guardar = () => { try { sessionStorage.setItem(CLAVE_HIST, JSON.stringify(hist.slice(-24))); } catch {} };
  function periodo() {
    const p = (typeof window.cpn2Periodo === 'function' ? window.cpn2Periodo() : window.CPN2_PERIODO) || {};
    return { anio: +p.anio || undefined, mes: +p.mes || undefined };
  }

  async function preguntar(q) {
    q = String(q || '').trim(); if (!q || enviando) return;
    const token = sessionStorage.getItem('cpn2_token');
    if (!token) { burbuja('e', 'Tu sesión venció. Volvé a ingresar.'); return; }
    enviando = true; btn.disabled = true; ta.value = ''; sug.style.display = 'none';
    burbuja('u', q);
    const espera = burbuja('a', ''); espera.innerHTML = '<span class="ia-dots"><span></span><span></span><span></span></span>';
    try {
      const r = await fetch(API + '/api/chat', { method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token },
        body: JSON.stringify({ q, historial: hist.slice(-12), ...periodo() }) });
      const j = await r.json().catch(() => ({}));
      espera.remove();
      if (r.status === 401) { burbuja('e', 'Tu sesión venció. Volvé a ingresar.'); return; }
      if (!r.ok || !j.a) { burbuja('e', j.error || 'No pudimos obtener una respuesta. Probá de nuevo en un rato.'); return; }
      const texto = j.a + (j.truncada ? '\n\n*(La respuesta se cortó por largo: pedime que siga o que resuma.)*' : '');
      burbuja('a', texto);
      hist.push({ rol: 'usuario', texto: q }, { rol: 'asistente', texto }); guardar();
    } catch {
      espera.remove(); burbuja('e', 'No se pudo conectar con el servidor. Revisá tu conexión.');
    } finally { enviando = false; btn.disabled = false; ta.focus(); }
  }

  fab.onclick = () => { box.classList.toggle('on'); if (box.classList.contains('on')) ta.focus(); };
  box.querySelector('[data-x="cerrar"]').onclick = () => box.classList.remove('on');
  box.querySelector('[data-x="nuevo"]').onclick = () => { hist = []; guardar(); pintar(); };
  form.onsubmit = e => { e.preventDefault(); preguntar(ta.value); };
  ta.onkeydown = e => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); form.requestSubmit(); } };
  ta.oninput = () => { ta.style.height = 'auto'; ta.style.height = Math.min(ta.scrollHeight, 120) + 'px'; };
  window.cpn2Asistente = { abrir: () => { box.classList.add('on'); ta.focus(); }, preguntar: q => { box.classList.add('on'); preguntar(q); } };
  pintar();
})();
