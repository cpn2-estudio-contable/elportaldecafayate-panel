import { WorkerMailer } from 'worker-mailer';
import { analizar, asistente, dentroDelLimite, IAError, MAX_INSTRUCCION, MAX_TEXTO } from './ia.js';
import { armarContexto } from './panel-contexto.js';
import { leerCierrePDF, leerBancoExcel, limpiarFilas, asistenteOperario, MAX_PDF_BYTES } from './ia-carga.js';
import { leerFormatoBanco } from './banco-formatos.js';
import { sincronizar, dataposConfigurado, DataposError } from './datapos.js';
import { totalesPorTurno, totalesAcreditados, operacionesTurno } from './conciliacion.js';
import { redactarReclamo, enviarReclamo, limpiarAdjuntos, limpiarChat, numeroReclamo } from './reclamos.js';
// API · El Portal de Cafayate (CPN²)
// Cloudflare Worker. Secrets: DATABASE_URL (Neon), SMTP_USER/SMTP_PASS (mail), ANTHROPIC_API_KEY (IA, ver ia.js),
// DATAPOS_API_KEY/DATAPOS_API_SECRET (API de DATAPOS, ver datapos.js).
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
  'GET /api/indicadores/carga': 'ind_carga_inicio',  // auditor: ?anio&mes -> IPC, rubros de corto plazo, m³ y clasificación fijo/variable
  'POST /api/indicadores/cargar': 'ind_guardar',     // auditor: {tipo: ipc|posicion|volumen|pe_linea, anio, mes, ...}
  'GET /api/informes': 'informes_listar',           // ?anio&mes: informes mensuales (MVM y CPN²) con indicadores y autoría del mes
  'POST /api/informes': 'informe_guardar',          // auditor: {anio, mes, titulo, resumen, secciones, indicadores, estado}
  'GET /api/lotes': 'lotes_listar',                 // auditor: lotes de migración/importación y cuántos datos tiene cada uno
  'POST /api/lotes/asignar': 'lote_asignar_usuario', // auditor: {lote_id, usuario_id}: quién hizo esa carga, cuando se identifica
  'GET /api/mvm/historico': 'mvm_historico',        // ?anio: resultados mensuales en USD del tablero Power BI de MVM (2024-oct 2026)
  'GET /api/mvm/comparar': 'mvm_comparar',          // ?anio&mes: lo que calculaba MVM al lado de lo que calculamos nosotros
  // carga asistida por IA (db/12_carga_ia.sql): cierres de turno (PDF), bancos (Excel), stock y seguimiento de cobros
  'GET /api/cargaia/inicio': 'cargaia_inicio',      // turnos, medios, productos, bancos, pendientes, stock y últimas cargas
  'GET /api/operario/pendientes': 'operario_pendientes', // ?dias: qué cierres y extractos faltan
  'POST /api/cierre/confirmar': 'cierre_confirmar', // {lectura_id, sistema, fecha, turno, numero_cierre, ..., resumen, combustibles, cobros, remitos, tiradas, gastos, otros_ingresos, totalizadores, cambios}
  'POST /api/cierre/manual': 'cierre_manual_iniciar', // {} → {lectura_id}: cierre cargado a mano, sin PDF (db/19_carga_manual.sql)
  'GET /api/cierre/lista': 'cierre_listar',         // ?desde&hasta  |  ?id
  'POST /api/cierre/anular': 'cierre_anular',       // {id, motivo}: los litros vuelven al stock
  'GET /api/stock': 'stock_estado',
  'POST /api/stock/movimiento': 'stock_movimiento', // {tipo: compra|medicion|ajuste, producto_id, fecha, litros, comprobante, observacion}
  'POST /api/banco/confirmar': 'banco_confirmar',   // {lectura_id, banco, cuenta, reemplazar?, dias:[{fecha, saldo_inicial, saldo_final, grupos}], cambios}
  'GET /api/banco/lista': 'banco_listar',           // ?desde&hasta&banco
  'POST /api/banco/movimientos': 'banco_movs_guardar', // detalle del extracto en partes: {banco, cuenta, archivo, empresa_cuit, movs:[[fecha, ref, causal, concepto, importe, saldo, orden]], conciliar?: {desde, hasta}}
  'GET /api/banco/conciliacion': 'banco_conciliacion',  // ?banco&desde&hasta: emparejado, por revisar, sin respaldo en el banco y ventas con QR por día
  'POST /api/banco/conciliacion': 'banco_conciliacion_accion', // {cliente:{id, cliente_id}} | {revisado:{id, nota}} | {pendiente:id} | {vincular:{id, ref_tipo, ref_id}} | {desvincular:id} | {avisar:{tipo, id, nota}} | {conciliar:{banco, desde, hasta}}
  'GET /api/seguimiento/cobros': 'seguimiento_cobros', // ?anio&mes: vendido (cierres) vs acreditado (bancos)
  // cierre de Z-System (db/13_cierre_zsystem.sql): remitos por cliente, tiradas y gastos
  'GET /api/playa/seguimiento': 'playa_seguimiento', // ?desde&hasta: remitos por cliente, tiradas (y huecos en la numeración), gastos por concepto
  'GET /api/playa/cuentas': 'playa_cuentas',           // ?desde&hasta[&cliente_id]: rendiciones por playero y cuenta corriente de clientes con remito
  'POST /api/cliente/cobranza': 'cliente_cobranza',     // {cliente_id, fecha, importe, medio, detalle} o {anular: id}
  // Bases de los operarios (16): formularios por perfil, caja de playa/Refishop, depósitos, préstamos, precios y avisos
  'GET /api/perfil': 'perfil_carga',                // formularios y cajas del usuario + avisos sin leer
  'GET /api/perfiles': 'perfiles_listar',           // auditor
  'POST /api/perfiles': 'perfil_guardar',           // auditor: {usuario_id, formularios[], fuentes[]}
  'GET /api/avisos': 'avisos_listar',               // ?todos
  'POST /api/avisos/leido': 'aviso_leido',          // {ids: [...]}
  'POST /api/caja': 'caja_guardar',                 // movimiento de caja: {fuente_id, fecha, concepto_id, importe, sentido?, fuente_destino_id?, cliente_id?, tercero_id?, prestamo_id?, turno?, ...}
  'GET /api/caja/libro': 'caja_libro',              // ?fuente_id&desde&hasta: libro con saldo, control por turno y tiradas por recibir
  'POST /api/caja/tiradas': 'tiradas_recibir',      // {fuente_id, fecha, ids[]}: entran a la caja las tiradas del cierre
  'POST /api/caja/arqueo': 'arqueo_guardar',        // {fuente_id, fecha, billetes{"20000": n, ...}, otros, observacion}
  'GET /api/depositos': 'depositos_gestion',
  'POST /api/depositos': 'depositos_gestion',       // {controlar: [ids]} | {alta: {fecha, importe, tercero_id, comprobante, observacion, prestamo_id}}
  'GET /api/prestamos': 'prestamos_gestion',
  'POST /api/prestamos': 'prestamos_gestion',       // {alta: {...}} | {mov: {...}} | {cheque: {id, estado}} | {cancelar: id}
  'GET /api/precios': 'precios_gestion',
  'POST /api/precios': 'precios_gestion',           // {fecha, turno?, precios: [{producto_id, precio}]}
  'POST /api/gasto/concepto': 'concepto_gasto_clasificar', // auditor: {id, tipo: fijo|variable|sin_clasificar, rubro}
  // DATAPOS (db/21_datapos.sql): costo por procesadora, impuestos, a acreditar, alertas y última sincronización
  // conciliación de tarjetas por turno (db/22_conciliacion_tarjetas.sql): planilla contra DATAPOS, sólo totales
  'GET /api/conciliacion': 'conciliacion_ver',      // ?desde&hasta: cada turno con planilla, DATAPOS, diferencia y caja real
  'POST /api/conciliacion': 'conciliacion_accion',  // {corregir:{cierre_id, tarjetas, nota}} | {justificar:{cierre_id, nota}} | {reabrir: cierre_id}
  'GET /api/conciliacion/banco': 'conciliacion_banco', // ?desde&hasta: lo que DATAPOS informa como acreditado contra el extracto, por día
  // DDJJ Res. 1104 (db/23_ddjj_1104.sql): precios y volúmenes del mes; el TXT lo arma ddjj.js en el navegador y no se guarda
  'GET /api/ddjj1104': 'ddjj1104_ver',              // auditor: ?anio&mes -> CUIT, operador, litros y último precio por producto
  'POST /api/ddjj1104': 'ddjj1104_guardar',         // auditor: {cuit, operador}
  'GET /api/datapos/resumen': 'datapos_resumen',    // ?desde&hasta (fechas de liquidación; por defecto el mes en curso)
};
const RUTAS_GRANDES = new Set(['POST /api/cierre/confirmar', 'POST /api/banco/confirmar', 'POST /api/banco/movimientos']);   // admiten hasta 80 KB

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
// período pedido (año y mes); por defecto el del tablero
function periodo(a, m) {
  return { anio: Number.isInteger(+a) && +a >= 2020 && +a <= 2100 ? +a : 2026, mes: Number.isInteger(+m) && +m >= 1 && +m <= 12 ? +m : 9 };
}
async function sha256(bytes) {
  return [...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))].map(x => x.toString(16).padStart(2, '0')).join('');
}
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

// --- Ayuda del estudio: la consulta sale desde admin@ (SMTP_USER) a los auditores, con respuesta directa al usuario ---
const MAIL_OK = /^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/;
async function enviarConsulta(env, u, mailUsuario, b) {
  const consulta = String(b.consulta || '').trim().slice(0, 4000);
  const preguntaIA = String(b.pregunta_ia || '').trim().slice(0, 2000);
  const desdeIA = b.origen === 'ia';
  const vista = String(b.vista || '').replace(/[^a-z]/gi, '').slice(0, 20);
  const aud = await sql(env, `SELECT u.nombre, u.email FROM usuarios u JOIN roles r ON r.codigo = u.rol
    WHERE r.puede_ver_auditoria AND u.activo AND u.email_verificado AND u.email IS NOT NULL`);
  const para = aud.filter(a => MAIL_OK.test(a.email)).map(a => ({ name: a.nombre, email: a.email }));
  if (!para.length) para.push({ name: 'CPN² Estudio Contable', email: env.SMTP_USER });
  const fecha = new Date().toLocaleString('es-AR', { timeZone: 'America/Argentina/Salta' });
  const asunto = `Consulta de ${u.nombre} · El Portal de Cafayate${desdeIA ? ' (desde CPN² IA)' : ''}`;
  const filas = [['Usuario', `${u.nombre} (${u.rol_nombre || u.rol || ''})`], ['Mail', mailUsuario || 'sin mail registrado'],
    ['Origen', desdeIA ? 'Derivada por CPN² IA (no pudo responderla)' : 'Escrita por el usuario'], ['Sección', vista || '—'], ['Fecha', fecha]];
  const texto = `Nueva consulta desde el portal de El Portal de Cafayate\n\n` + filas.map(([k, v]) => `${k}: ${v}`).join('\n') +
    `\n\nConsulta:\n${consulta}` + (preguntaIA ? `\n\nPregunta original al asistente:\n${preguntaIA}` : '') +
    (mailUsuario ? `\n\nRespondé este mail y le llega directo a ${mailUsuario}.` : '');
  const html = `<div style="font-family:Arial,sans-serif;max-width:560px;color:#111322">
    <p style="color:#7a7f8c;font-size:12px;margin:0 0 6px">El Portal de Cafayate · Ayuda del estudio</p>
    <h2 style="margin:0 0 12px;font-size:18px">Nueva consulta de ${esc(u.nombre)}</h2>
    <table style="font-size:13px;border-collapse:collapse;margin-bottom:12px">${filas.map(([k, v]) =>
      `<tr><td style="color:#7a7f8c;padding:2px 12px 2px 0">${k}</td><td><b>${esc(v)}</b></td></tr>`).join('')}</table>
    <div style="background:#f1f0ff;border-radius:10px;padding:12px 14px;white-space:pre-wrap;font-size:14px">${esc(consulta)}</div>
    ${preguntaIA ? `<p style="font-size:12px;color:#7a7f8c;margin:12px 0 4px">Pregunta original al asistente:</p>
    <div style="border:1px solid #e8e9ee;border-radius:10px;padding:10px 12px;white-space:pre-wrap;font-size:13px">${esc(preguntaIA)}</div>` : ''}
    ${mailUsuario ? `<p style="font-size:12px;color:#7a7f8c;margin-top:16px">Respondé este mail y le llega directo a ${esc(mailUsuario)}.</p>` : ''}</div>`;
  const mailer = await WorkerMailer.connect({
    host: env.SMTP_HOST || 'smtp.gmail.com', port: 465, secure: true,
    credentials: { username: env.SMTP_USER, password: env.SMTP_PASS }, authType: 'plain',
  });
  try {
    await mailer.send({ from: { name: 'Portal El Portal de Cafayate', email: env.SMTP_USER }, to: para,
      ...(mailUsuario ? { reply: { name: u.nombre, email: mailUsuario } } : {}), subject: asunto, text: texto, html });
  } finally { await mailer.close().catch(() => {}); }
  return para.length;
}

// --- DATAPOS: trae la API y guarda en la base, dejando registro de cada corrida ---
async function sincronizarDatapos(env, origen, p = {}) {
  const reg = await fn(env, 'SELECT datapos_sync_registrar($1::jsonb)', [JSON.stringify({ origen, desde: p.desde, hasta: p.hasta })]);
  try {
    const r = await sincronizar(env, async (tipo, filas) => {
      const g = await fn(env, 'SELECT datapos_guardar($1, $2::jsonb)', [tipo, JSON.stringify(filas)]);
      if (!g || !g.ok) throw new DataposError(`No se pudo guardar ${tipo}: ${(g && g.error) || 'sin respuesta'}`, 500);
    }, p);
    await fn(env, 'SELECT datapos_sync_registrar($1::jsonb)', [JSON.stringify({ id: reg.id, ok: true, cantidades: r.cantidades })]);
    return { ok: true, ...r };
  } catch (e) {
    await fn(env, 'SELECT datapos_sync_registrar($1::jsonb)', [JSON.stringify({ id: reg.id, ok: false, error: String(e && e.message || e) })])
      .catch(() => {});
    throw e;
  }
}

// mail confirmado del usuario (para el Reply-To de reclamos y consultas)
async function mailDe(env, u) {
  const [fila] = await sql(env, 'SELECT email FROM usuarios WHERE id = $1 AND email_verificado', [u.id]);
  return fila && MAIL_OK.test(fila.email) ? fila.email : '';
}

export default {
  async fetch(req, env) {
    if (req.method === 'OPTIONS') return new Response(null, { headers: cors(req) });
    const url = new URL(req.url), p = url.pathname;
    const ip = req.headers.get('CF-Connecting-IP'), ua = (req.headers.get('User-Agent') || '').slice(0, 200);
    try {
      if (p === '/api/status') return resp(req, { ok: true, ia: !!env.ANTHROPIC_API_KEY, mail: !!(env.SMTP_USER && env.SMTP_PASS), datapos: dataposConfigurado(env) });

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

      // ---------- Ayuda del estudio: consulta por mail a los auditores (escrita a mano o armada por CPN² IA) ----------
      if (p === '/api/ayuda' && req.method === 'POST') {
        if (!mailOn(env)) return resp(req, { ok: false, error: 'El envío por mail no está activo. Escribinos por WhatsApp.' }, 503);
        if (!(await dentroDelLimite(env, [u.id != null && `ayuda:u:${u.id}`, ip && `ayuda:ip:${ip}`])))
          return resp(req, { ok: false, error: 'Mandaste varias consultas seguidas. Esperá un minuto y probá de nuevo.' }, 429);
        const b = await body(req);
        const consulta = String(b.consulta || '').trim();
        if (consulta.length < 5) return resp(req, { ok: false, error: 'Escribí tu consulta' }, 400);
        if (consulta.length > 4000) return resp(req, { ok: false, error: 'La consulta supera 4000 caracteres' }, 413);
        const [fila] = await sql(env, 'SELECT email FROM usuarios WHERE id = $1 AND email_verificado', [u.id]);
        let mailUsuario = fila && MAIL_OK.test(fila.email) ? fila.email : '';
        const otro = String(b.email || '').trim();      // sólo si no tiene mail confirmado en la plataforma
        if (!mailUsuario && otro) {
          if (!MAIL_OK.test(otro) || otro.length > 120) return resp(req, { ok: false, error: 'Revisá el mail de respuesta' }, 400);
          mailUsuario = otro;
        }
        try {
          const n = await enviarConsulta(env, u, mailUsuario, b);
          return resp(req, { ok: true, enviados: n, responder_a: mailUsuario });
        } catch (e) {
          console.error('Error enviando consulta', e && e.message);
          return resp(req, { ok: false, error: 'No pudimos enviar el mail. Probá de nuevo o escribinos por WhatsApp.' }, 502);
        }
      }

      // ---------- DATAPOS: sincronizar a pedido (auditor). La automática corre sola todos los días (scheduled) ----------
      if (p === '/api/datapos/sincronizar' && req.method === 'POST') {
        if (!u.puede_ver_auditoria) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        if (!dataposConfigurado(env)) return resp(req, { ok: false, error: 'Falta configurar la credencial de DATAPOS' }, 503);
        const b = await body(req);
        try {
          return resp(req, await sincronizarDatapos(env, 'manual', { desde: b.desde, hasta: b.hasta }));
        } catch (e) {
          if (e instanceof DataposError) return resp(req, { ok: false, error: e.message }, e.status);
          throw e;
        }
      }

      // ---------- Conciliación: consulta DATAPOS en vivo. "actualizar" guarda sólo los totales; "operaciones" muestra el detalle y no guarda nada ----------
      if ((p === '/api/conciliacion/actualizar' && req.method === 'POST') || (p === '/api/conciliacion/operaciones' && req.method === 'GET')) {
        const ver = req.method === 'GET', b = ver ? { franja: url.searchParams.get('franja') } : await body(req);
        // las ventanas las arma la base, que además controla el permiso
        const v = await fn(env, 'SELECT conc_ventanas($1, $2::jsonb)', [token(req), JSON.stringify(ver ? { franja: b.franja } : { desde: b.desde, hasta: b.hasta })]);
        if (!v || !v.ok) return resp(req, v || { ok: false, error: 'Sin respuesta' }, v && v.error === 'Sin permiso' ? 403 : 200);
        if (!dataposConfigurado(env)) return resp(req, { ok: false, error: 'Falta configurar la credencial de DATAPOS' }, 503);
        try {
          if (ver) return resp(req, v.turnos.length ? { ok: true, ...(await operacionesTurno(env, v.turnos[0])) } : { ok: false, error: 'No encontramos ese turno' });
          const t = b.pagos ? await totalesAcreditados(env, b.desde, b.hasta) : await totalesPorTurno(env, v.turnos);
          await fn(env, 'SELECT conc_totales_guardar($1::jsonb)', [JSON.stringify(t)]);
          return resp(req, { ok: true, turnos: (t.turnos || []).length });
        } catch (e) {
          if (e instanceof DataposError) return resp(req, { ok: false, error: e.message }, e.status === 401 ? 502 : e.status);   // 401 cerraría la sesión del usuario
          throw e;
        }
      }

      // ---------- Observación al estudio: sale del chat cuando la IA no pudo resolverlo. La IA resume la charla y sale por mail con los adjuntos ----------
      if (p === '/api/reclamo' && req.method === 'POST') {
        if (!mailOn(env)) return resp(req, { ok: false, error: 'El envío por mail no está activo. Escribinos por WhatsApp.' }, 503);
        if (!(await dentroDelLimite(env, [u.id != null && `reclamo:u:${u.id}`, ip && `reclamo:ip:${ip}`])))
          return resp(req, { ok: false, error: 'Mandaste varias observaciones seguidas. Esperá un minuto y probá de nuevo.' }, 429);
        const b = await body(req);
        const descripcion = String(b.descripcion || '').trim();
        if (descripcion.length < 5) return resp(req, { ok: false, error: 'Contá en pocas palabras qué pasó' }, 400);
        if (descripcion.length > 4000) return resp(req, { ok: false, error: 'La descripción supera 4000 caracteres' }, 413);
        const { adjuntos, error } = limpiarAdjuntos(b.adjuntos);
        if (error) return resp(req, { ok: false, error }, 400);
        const seccion = String(b.seccion || '').replace(/[^\p{L} ,.-]/gu, '').slice(0, 60);
        const chat = limpiarChat(b.historial, 20);
        const mailUsuario = await mailDe(env, u);
        let redaccion = null;
        try { redaccion = await redactarReclamo(env, { descripcion, adjuntos, seccion, chat }); }
        catch (e) { console.error('Observación: la IA no pudo redactarla, sale el texto original', e && e.message); }
        const numero = numeroReclamo();
        try {
          await enviarReclamo(env, { numero, u, mailUsuario, descripcion, redaccion, adjuntos, seccion, chat });
          return resp(req, { ok: true, numero, redaccion, responder_a: mailUsuario });
        } catch (e) {
          console.error('Error enviando observación', e && e.message);
          return resp(req, { ok: false, error: 'No pudimos enviar la observación. Probá de nuevo o escribinos por WhatsApp.' }, 502);
        }
      }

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
        if (JSON.stringify(datos).length > (RUTAS_GRANDES.has(req.method + ' ' + p) ? 80000 : 20000)) return resp(req, { ok: false, error: 'Datos demasiado grandes' }, 413);
        const r = await fn(env, `SELECT ${ruta}($1, $2::jsonb)`, [token(req), JSON.stringify(datos)]);
        return resp(req, r || { ok: false, error: 'Sin respuesta' }, r && r.error === 'Sin permiso' ? 403 : 200);
      }

      // indicadores de gestión: pesos constantes (IPC), liquidez de corto plazo y punto de equilibrio en m³
      if (p === '/api/indicadores' && req.method === 'GET') {
        if (!u.puede_ver_reportes) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        const { anio, mes } = periodo(url.searchParams.get('anio'), url.searchParams.get('mes'));
        return resp(req, await fn(env, 'SELECT api_indicadores($1,$2)', [anio, mes]));
      }

      if (p === '/api/data' && req.method === 'GET') {
        if (!u.puede_ver_reportes) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        const anio = +url.searchParams.get('anio') || 2026, mes = +url.searchParams.get('mes') || 9;
        return resp(req, await fn(env, 'SELECT api_datos($1,$2)', [anio, mes]));
      }

      // ---------- carga con IA (operarios): leer el PDF del cierre, leer el Excel del banco, asistente de carga ----------
      if ((p === '/api/ia/cierre' || p === '/api/ia/banco' || p === '/api/ia/operario') && req.method === 'POST') {
        if (!u.puede_cargar) return resp(req, { ok: false, error: 'Sin permiso' }, 403);
        const idUsuario = u.id ?? u.usuario_id ?? u.dni;
        if (!(await dentroDelLimite(env, [idUsuario != null && `u:${idUsuario}`, ip && `ip:${ip}`])))
          return resp(req, { ok: false, error: 'Demasiados pedidos a la IA. Esperá un minuto y probá de nuevo.' }, 429);
        const b = await body(req);
        const tk = token(req);
        try {
          const inicio = await fn(env, 'SELECT cargaia_inicio($1, $2::jsonb)', [tk, '{}']);
          if (!inicio || !inicio.ok) return resp(req, inicio || { ok: false, error: 'Sin respuesta' }, 403);

          if (p === '/api/ia/operario') {
            const { adjuntos, error } = limpiarAdjuntos(b.adjuntos);
            if (error) return resp(req, { ok: false, error }, 400);
            const q = String(b.q || '').trim() || (adjuntos.length ? 'Te adjunto esto, ¿me ayudás?' : '');
            if (!q) return resp(req, { ok: false, error: 'Escribí una pregunta' }, 400);
            if (q.length > MAX_INSTRUCCION) return resp(req, { ok: false, error: `La pregunta supera ${MAX_INSTRUCCION} caracteres` }, 413);
            const { usuario: _, ...estado } = inicio;
            const secciones = (Array.isArray(b.secciones) ? b.secciones : []).slice(0, 15).map(x => String(x || '').replace(/[^\p{L} ,.-]/gu, '').slice(0, 40)).filter(Boolean);
            const r = await asistenteOperario(env, estado, b.historial, q, u.nombre, adjuntos, String(b.seccion || '').slice(0, 60), secciones);
            // si no pudo resolverlo, la IA agrega "DERIVAR: ..." -> el navegador arma el mail al estudio y el usuario lo confirma
            let a = r.respuesta, derivar = null;
            const m = a.match(/^\s*DERIVAR:\s*(.+)$/m);
            if (m) {
              a = (a.slice(0, m.index) + a.slice(m.index + m[0].length)).replace(/\n{3,}/g, '\n\n').trim();
              derivar = m[1].trim().slice(0, 2000);
            }
            return resp(req, { ok: true, a, truncada: r.truncada, derivar, mail: mailOn(env) });
          }

          const nombre = String(b.nombre || '').replace(/[^\p{L}\p{N} ._()-]/gu, '').slice(0, 120);
          let tipo, hash, leer;
          if (p === '/api/ia/cierre') {
            tipo = 'cierre_pdf';
            const b64 = String(b.pdf || '').replace(/^data:[^,]*,/, '').replace(/\s/g, '');
            if (!b64 || !/^[A-Za-z0-9+/]+=*$/.test(b64)) return resp(req, { ok: false, error: 'Subí el PDF del cierre' }, 400);
            if (b64.length * 3 / 4 > MAX_PDF_BYTES) return resp(req, { ok: false, error: 'El PDF supera 8 MB' }, 413);
            const bytes = Uint8Array.from(atob(b64), c => c.charCodeAt(0));
            if (String.fromCharCode(...bytes.slice(0, 5)) !== '%PDF-') return resp(req, { ok: false, error: 'El archivo no es un PDF' }, 400);
            hash = await sha256(bytes);
            leer = () => leerCierrePDF(env, b64, inicio);
          } else {
            tipo = 'banco_excel';
            const banco = (inicio.bancos || []).find(x => x.codigo === b.banco);
            if (!banco) return resp(req, { ok: false, error: 'Elegí el banco' }, 400);
            const filas = limpiarFilas(b.filas);
            hash = await sha256(new TextEncoder().encode(banco.codigo + JSON.stringify(filas)));
            // Macro y Nación tienen formato fijo: se leen sin IA. Si el Excel es del otro banco, se avisa antes de leer nada.
            const hoy = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Argentina/Buenos_Aires' }).format(new Date());
            const fijo = leerFormatoBanco(filas, hoy);
            if (fijo && fijo.banco !== banco.codigo) {
              const otro = (inicio.bancos || []).find(x => x.codigo === fijo.banco);
              return resp(req, { ok: false, error: `Este Excel es de ${otro ? otro.nombre : fijo.banco}, no de ${banco.nombre}. Elegí ese banco arriba y volvé a subirlo.` }, 400);
            }
            leer = fijo ? async () => ({ lectura: fijo.lectura, uso: null })
              : () => leerBancoExcel(env, filas, { banco: banco.codigo, banco_nombre: banco.nombre, nombre });
          }
          // ¿ya se cargó este mismo archivo? Entonces no se gasta IA
          const previa = await fn(env, 'SELECT ia_lectura_previa($1, $2::jsonb)', [tk, JSON.stringify({ tipo, hash })]);
          if (previa && previa.ya_cargado) return resp(req, { ok: false, ya_cargado: previa.ya_cargado,
            error: tipo === 'cierre_pdf' ? `Este PDF ya se cargó (${previa.ya_cargado.turno}, ${previa.ya_cargado.fecha}, por ${previa.ya_cargado.por}).`
              : `Este Excel ya se cargó (${previa.ya_cargado.fecha}, por ${previa.ya_cargado.por}).` });

          const { lectura, uso } = await leer();
          const valido = tipo === 'cierre_pdf' ? !!lectura.es_cierre_turno : !!(lectura.es_extracto && lectura.dias.length);
          // cierre leído: ¿ya está cargado (reimpresión, mismo turno), repite tiradas o remitos, o faltan cierres en la numeración?
          if (tipo === 'cierre_pdf' && valido) {
            try {
              const ctl = await fn(env, 'SELECT cierre_control_previo($1, $2::jsonb)', [tk, JSON.stringify({
                numero_cierre: lectura.numero_cierre, centro_costo: lectura.centro_costo, fecha: lectura.fecha, turno: lectura.turno,
                tiradas: (lectura.tiradas || []).map(x => x.comprobante), remitos: (lectura.remitos || []).map(x => x.comprobante) })]);
              if (ctl && ctl.ok) { lectura.duplicado = !!ctl.duplicado; lectura.controles = ctl.avisos || []; }
            } catch (e) { console.error('cierre_control_previo', String(e && e.message || e).slice(0, 200)); }
          }
          // días del Excel que ya están cargados: se muestran, pero no se proponen para guardar
          if (tipo === 'banco_excel' && valido) {
            try {
              const fs = lectura.dias.map(d => d.fecha).sort();
              const ya = await fn(env, 'SELECT banco_listar($1, $2::jsonb)', [tk, JSON.stringify({ banco: b.banco, desde: fs[0], hasta: fs[fs.length - 1] })]);
              const cargados = new Map(((ya && ya.dias) || []).map(d => [String(d.fecha).slice(0, 10), d.por]));
              for (const d of lectura.dias) {
                if (!Array.isArray(d.avisos)) { d.avisos = []; d.sugerido = true; }
                if (cargados.has(d.fecha)) { d.ya_cargado = cargados.get(d.fecha) || true; d.sugerido = false; }
              }
            } catch (e) { console.error('banco_listar', String(e && e.message || e).slice(0, 200)); }
          }
          if (tipo === 'banco_excel' && valido && ['nacion', 'macro'].includes(lectura.banco_detectado) && lectura.banco_detectado !== b.banco)
            lectura.advertencias.unshift(`Elegiste ${b.banco === 'nacion' ? 'Banco Nación' : 'Banco Macro'} pero el archivo parece de ${lectura.banco_detectado === 'nacion' ? 'Banco Nación' : 'Banco Macro'}.`);
          const reg = await fn(env, 'SELECT ia_lectura_registrar($1, $2::jsonb)', [tk, JSON.stringify({ tipo, nombre, hash, valido,
            motivo: lectura.motivo || '', resultado: lectura, uso })]);
          return resp(req, { ok: true, lectura_id: reg && reg.id, valido, lectura });
        } catch (e) {
          if (e instanceof IAError) return resp(req, { ok: false, error: e.message }, e.status);
          throw e;
        }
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
            const { anio, mes } = periodo(b.anio, b.mes);
            const [d, ind] = await Promise.all([
              fn(env, 'SELECT api_datos($1,$2)', [anio, mes]),
              // si la migración 06 todavía no se corrió, el asistente sigue andando sin indicadores
              fn(env, 'SELECT api_indicadores($1,$2)', [anio, mes]).catch(e => { console.error('api_indicadores', e && e.message); return null; }),
            ]);
            const r = await asistente(env, armarContexto(d, anio, mes, ind), b.historial, q,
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

  // tarea programada (triggers.crons en wrangler.jsonc): DATAPOS todos los días a las 7:00 de Argentina
  async scheduled(event, env, ctx) {
    if (!dataposConfigurado(env)) { console.log('DATAPOS sin credencial: no se sincroniza'); return; }
    ctx.waitUntil(sincronizarDatapos(env, 'cron')
      .then(r => console.log('DATAPOS sincronizado', JSON.stringify(r.cantidades)))
      .catch(e => console.error('DATAPOS error', String(e && e.message || e).slice(0, 300))));
  },
};
