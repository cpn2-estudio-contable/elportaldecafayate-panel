import { WorkerMailer } from 'worker-mailer';
import { analizar, asistente, dentroDelLimite, IAError, MAX_INSTRUCCION, MAX_TEXTO } from './ia.js';
import { armarContexto } from './panel-contexto.js';
// API · El Portal de Cafayate (CPN²)
// Cloudflare Worker. Secrets: DATABASE_URL (Neon), SMTP_USER/SMTP_PASS (mail), ANTHROPIC_API_KEY (IA, ver ia.js).
// Toda la lógica de usuarios vive en Neon (funciones auth_*); acá sólo se valida, se llama y se responde.

const ORIGENES = ['https://elportaldecafayate.com.ar', 'https://www.elportaldecafayate.com.ar',
  'http://localhost:8080', 'http://127.0.0.1:8080'];

// Rutas del módulo de carga: "MÉTODO /ruta" -> función de la base (siempre fija, nunca viene del pedido)
const RUTAS = {
  'GET /api/carga/inicio': 'carga_inicio',          // conceptos, cajas y parámetros para el formulario
  'POST /api/carga': 'carga_guardar',               // nueva carga
  'GET /api/carga/lista': 'carga_listar',           // ?desde&hasta&estado&fuente_id&concepto_id&usuario_id&origen
  'POST /api/carga/anular': 'carga_anular',         // {id, motivo}
  'GET /api/carga/resumen': 'carga_resumen',        // ?anio&mes: cumplimiento y análisis del mes
  'POST /api/carga/revisar': 'carga_revisar',       // auditor: {ids|id, estado, nota}
  'POST /api/param/concepto': 'param_concepto_guardar',
  'POST /api/param/fuente': 'param_fuente_guardar',
  'POST /api/param/general': 'param_general_guardar',
  'GET /api/usuarios': 'usuarios_listar',
  'POST /api/usuarios': 'usuario_crear',            // {dni, nombre, rol}: contraseña inicial 12345
  'POST /api/usuarios/actualizar': 'usuario_actualizar',   // {id, accion: blanquear|activar|desactivar|rol|nombre}
};

// --- Neon por HTTP (sin dependencias) ---
async function sql(env, query, params = []) {
  const host = new URL(env.DATABASE_URL.replace(/^postgres(ql)?:/, 'https:')).hostname;
  const r = await fetch(`https://${host}/sql`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'Neon-Connection-String': env.DATABASE_URL },
    body: JSON.stringify({ query, params }),
  });
  if (!r.ok) throw new Error(`DB ${r.status}: ${(await r.text()).slice(0, 300)}`);
  return (await r.json()).rows;
}
const json1 = v => (typeof v === 'string' ? JSON.parse(v) : v);
async function fn(env, query, params) {             // función que devuelve un único jsonb
  const rows = await sql(env, query, params);
  return rows.length ? json1(Object.values(rows[0])[0]) : null;
}

// --- utilidades HTTP ---
function cors(req) {
  const o = req.headers.get('Origin');
  return {
    'Access-Control-Allow-Origin': ORIGENES.includes(o) ? o : ORIGENES[0],
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, Authorization',
    'Access-Control-Max-Age': '86400', 'Vary': 'Origin',
  };
}
const resp = (req, body, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...cors(req) } });
const token = req => (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '').trim();
const dniOk = d => /^[0-9]{7,8}$/.test(String(d || ''));
async function body(req) { try { return await req.json(); } catch { return {}; } }

async function usuario(req, env) {
  const t = token(req);
  if (!/^[0-9a-f]{64}$/.test(t)) return null;
  return fn(env, 'SELECT auth_sesion($1)', [t]);
}

// --- mail de recuperación: sale desde la cuenta de Google Workspace del estudio (SMTP de Gmail) ---
// Secrets: SMTP_USER (admin@cpn2estudiocontable.com.ar) y SMTP_PASS (contraseña de aplicación de Google)
const mailOn = env => !!(env.SMTP_USER && env.SMTP_PASS);
const esc = s => String(s || '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
async function enviarCodigo(env, para, nombre, codigo, tipo = 'recuperar') {
  if (!mailOn(env)) { console.log('SMTP no configurado; no se envió el código'); return false; }
  nombre = esc(nombre);
  const verif = tipo === 'verificar';
  const asunto = verif ? 'Confirmá tu mail · El Portal de Cafayate' : 'Código para recuperar tu acceso · El Portal de Cafayate';
  const frase = verif ? 'Tu código para confirmar este mail en el portal es:' : 'Tu código para recuperar el acceso al portal es:';
  const vence = verif ? 'Vence en 30 minutos.' : 'Vence en 15 minutos.';
  const texto = `Hola ${nombre},\n\n${frase} ${codigo}\n` +
    `${vence} Si no lo pediste, ignorá este mensaje.\n\n` +
    `Soporte CPN² Estudio Contable · WhatsApp +54 3838 473620 · ${env.SMTP_USER}`;
  const html = `<div style="font-family:Arial,sans-serif;max-width:460px;color:#111322">
    <p style="color:#7a7f8c;font-size:12px;margin:0 0 6px">El Portal de Cafayate · Estación · Refishop</p>
    <h2 style="margin:0 0 12px;font-size:18px">Hola ${nombre},</h2>
    <p>${frase}</p>
    <p style="font-size:30px;font-weight:700;letter-spacing:6px;background:#f1f0ff;color:#5b4ee6;padding:12px 16px;border-radius:10px;text-align:center">${codigo}</p>
    <p style="color:#7a7f8c;font-size:13px">${vence} Si no lo pediste, ignorá este mensaje.</p>
    <hr style="border:0;border-top:1px solid #e8e9ee;margin:18px 0">
    <p style="font-size:12px;color:#7a7f8c">Soporte CPN² Estudio Contable · Chaile Pablo Nahuel<br>WhatsApp +54 3838 473620 · ${env.SMTP_USER}</p></div>`;
  try {
    const mailer = await WorkerMailer.connect({
      host: env.SMTP_HOST || 'smtp.gmail.com', port: 465, secure: true,
      credentials: { username: env.SMTP_USER, password: env.SMTP_PASS }, authType: 'plain',
    });
    await mailer.send({ from: { name: 'CPN² Estudio Contable', email: env.SMTP_USER }, to: { name: nombre, email: para },
      subject: asunto, text: texto, html });
    await mailer.close();
    return true;
  } catch (e) { console.error('Error enviando mail', e && e.message); return false; }
}

export default {
  async fetch(req, env) {
    if (req.method === 'OPTIONS') return new Response(null, { headers: cors(req) });
    const url = new URL(req.url), p = url.pathname;
    const ip = req.headers.get('CF-Connecting-IP'), ua = (req.headers.get('User-Agent') || '').slice(0, 200);
    try {
      if (p === '/api/status') return resp(req, { ok: true, ia: !!env.ANTHROPIC_API_KEY, mail: !!(env.SMTP_USER && env.SMTP_PASS) });

      // ---------- autenticación ----------
      if (p === '/api/auth/login' && req.method === 'POST') {
        const b = await body(req);
        if (!dniOk(b.dni) || !b.password) return resp(req, { ok: false, error: 'DNI o contraseña incorrectos' });
        const r = await fn(env, 'SELECT auth_login($1,$2,$3,$4)', [String(b.dni), String(b.password), ip, ua]);
        if (r && r.ok && !mailOn(env)) r.debe_verificar_mail = false;   // sin correo configurado no se exige el mail
        return resp(req, r);
      }
      if (p === '/api/auth/cambiar-pass' && req.method === 'POST') {
        const b = await body(req);
        return resp(req, await fn(env, 'SELECT auth_cambiar_pass($1,$2,$3)', [token(req), String(b.actual || ''), String(b.nueva || '')]));
      }
      if (p === '/api/auth/recuperar' && req.method === 'POST') {
        const b = await body(req);
        if (!dniOk(b.dni)) return resp(req, { ok: true });
        const r = await fn(env, 'SELECT auth_recuperar_pedir($1)', [String(b.dni)]);
        if (r && r.enviar) {
          const enviado = await enviarCodigo(env, r.email, r.nombre, r.codigo);
          return resp(req, { ok: true, email_mascara: r.email_mascara, enviado });   // el código NUNCA sale al navegador
        }
        return resp(req, { ok: true });
      }
      if (p === '/api/auth/recuperar/confirmar' && req.method === 'POST') {
        const b = await body(req);
        if (!dniOk(b.dni)) return resp(req, { ok: false, error: 'Código inválido o vencido' });
        return resp(req, await fn(env, 'SELECT auth_recuperar_confirmar($1,$2,$3)', [String(b.dni), String(b.codigo || ''), String(b.nueva || '')]));
      }
      // registrar mail: se manda un código al mail y recién queda validado al confirmarlo
      if (p === '/api/auth/mail/registrar' && req.method === 'POST') {
        if (!mailOn(env)) return resp(req, { ok: false, error: 'El envío de mails todavía no está activo. Consultá al estudio.' });
        const r = await fn(env, 'SELECT auth_mail_registrar($1,$2)', [token(req), String((await body(req)).email || '')]);
        if (!r || !r.ok) return resp(req, r || { ok: false, error: 'Sesión vencida' });
        const enviado = await enviarCodigo(env, r.email, r.nombre, r.codigo, 'verificar');
        if (!enviado) return resp(req, { ok: false, error: 'No pudimos enviar el mail. Revisá que esté bien escrito o probá en un rato.' });
        return resp(req, { ok: true, email: r.email });                         // el código NUNCA sale al navegador
      }
      if (p === '/api/auth/mail/confirmar' && req.method === 'POST') {
        return resp(req, await fn(env, 'SELECT auth_mail_confirmar($1,$2)', [token(req), String((await body(req)).codigo || '')]));
      }
      if (p === '/api/auth/logout' && req.method === 'POST') {
        if (token(req)) await sql(env, 'SELECT auth_logout($1)', [token(req)]);
        return resp(req, { ok: true });
      }

      // ---------- de acá en adelante, con sesión ----------
      const u = await usuario(req, env);
      if (!u) return resp(req, { ok: false, error: 'Sesión vencida' }, 401);
      if (u.debe_cambiar_pass) return resp(req, { ok: false, error: 'Tenés que cambiar la contraseña', cambiar: true }, 403);
      if (u.debe_verificar_mail && mailOn(env))
        return resp(req, { ok: false, error: 'Tenés que registrar y confirmar tu mail', verificar_mail: true }, 403);

      if (p === '/api/me') return resp(req, { ok: true, usuario: u });

      // ---------- carga de datos, parámetros y usuarios ----------
      // Cada ruta llama a una función de la base que recibe (token, datos) y controla ella misma el permiso.
      const ruta = RUTAS[req.method + ' ' + p];
      if (ruta) {
        let datos = {};
        if (req.method === 'GET') {
          for (const [k, v] of url.searchParams) if (v !== '') datos[k] = v;
        } else {
          datos = await body(req);
          if (!datos || typeof datos !== 'object' || Array.isArray(datos)) datos = {};
        }
        if (JSON.stringify(datos).length > 20000) return resp(req, { ok: false, error: 'Datos demasiado grandes' }, 413);
        const r = await fn(env, `SELECT ${ruta}($1, $2::jsonb)`, [token(req), JSON.stringify(datos)]);
        return resp(req, r || { ok: false, error: 'Sin respuesta' }, r && r.error === 'Sin permiso' ? 403 : 200);
      }

      if (p === '/api/data' && req.method === 'GET') {
        if (!u.puede_ver_reportes) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        const anio = +url.searchParams.get('anio') || 2026, mes = +url.searchParams.get('mes') || 9;
        return resp(req, await fn(env, 'SELECT api_datos($1,$2)', [anio, mes]));
      }

      // ---------- IA (Claude). Modelo y tokens fijos en ia.js; nada de eso viene de la request ----------
      if ((p === '/api/chat' || p === '/api/ia/analizar') && req.method === 'POST') {
        if (!u.puede_ver_reportes) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        const idUsuario = u.id ?? u.usuario_id ?? u.dni;
        if (!(await dentroDelLimite(env, [idUsuario != null && `u:${idUsuario}`, ip && `ip:${ip}`])))
          return resp(req, { ok: false, error: 'Demasiados pedidos a la IA. Esperá un minuto y probá de nuevo.' }, 429);
        const b = await body(req);
        try {
          if (p === '/api/chat') {                       // asistente del tablero: explica y analiza los paneles
            const q = String(b.q || '').trim();
            if (!q) return resp(req, { ok: false, error: 'Escribí una pregunta' }, 400);
            if (q.length > MAX_INSTRUCCION) return resp(req, { ok: false, error: `La pregunta supera ${MAX_INSTRUCCION} caracteres` }, 413);
            const anio = Number.isInteger(+b.anio) && +b.anio >= 2020 && +b.anio <= 2100 ? +b.anio : 2026;
            const mes = Number.isInteger(+b.mes) && +b.mes >= 1 && +b.mes <= 12 ? +b.mes : 9;
            const d = await fn(env, 'SELECT api_datos($1,$2)', [anio, mes]);
            const r = await asistente(env, armarContexto(d, anio, mes), b.historial, q,
              { nombre: u.nombre, rol: u.rol_nombre, vista: b.vista, panel: b.panel });
            return resp(req, { ok: true, a: r.respuesta, truncada: r.truncada });
          }
          const instruccion = String(b.instruccion || '').trim();
          const texto = typeof b.datos === 'string' ? b.datos : b.datos != null ? JSON.stringify(b.datos) : String(b.texto || '');
          if (!instruccion) return resp(req, { ok: false, error: 'Falta la instrucción' }, 400);
          if (instruccion.length > MAX_INSTRUCCION) return resp(req, { ok: false, error: `La instrucción supera ${MAX_INSTRUCCION} caracteres` }, 413);
          if (texto.length > MAX_TEXTO) return resp(req, { ok: false, error: `El texto a analizar supera ${MAX_TEXTO} caracteres` }, 413);
          const r = await analizar(env, instruccion, texto);
          return resp(req, { ok: true, respuesta: r.respuesta, truncada: r.truncada, uso: r.uso });
        } catch (e) {
          if (e instanceof IAError) return resp(req, { ok: false, error: e.message }, e.status);
          throw e;
        }
      }

      return resp(req, { ok: false, error: 'No encontrado' }, 404);
    } catch (e) {
      console.error(e);
      return resp(req, { ok: false, error: 'Error del servidor. Probá de nuevo en un momento.' }, 500);
    }
  },
};
