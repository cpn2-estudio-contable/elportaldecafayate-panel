// DATAPOS · trae de la API (https://api.datapos.com.ar, spec en /docs/openapi.yaml) liquidaciones, impuestos, ventas,
// calendario y contracargos, y los guarda en Neon con datapos_guardar (db/21_datapos.sql).
// Secrets del Worker: DATAPOS_API_KEY y DATAPOS_API_SECRET (credencial acotada de DATAPOS, solo para el panel).
// Se corre sola todos los días (cron en wrangler.jsonc) y a pedido del auditor (POST /api/datapos/sincronizar).

const BASE = 'https://api.datapos.com.ar';
const POR_PAGINA = 1000;          // máximo que acepta la API; si se pide más, vuelve en silencio al valor por defecto
const MAX_PAGINAS = 40;           // tope de seguridad por listado
const PARTE = 300;                // filas por llamada a la base

export class DataposError extends Error {
  constructor(message, status = 502) { super(message); this.status = status; }
}

export const dataposConfigurado = env => !!(env.DATAPOS_API_KEY && env.DATAPOS_API_SECRET);

// ---------- normalización: la API manda importes como texto ("1375.00" o "66,104.00") y fechas en dos formatos ----------
export function num(v) {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(String(v).replace(/,/g, ''));
  return Number.isFinite(n) ? n : null;
}
export function fecha(v) {                       // "DD/MM/AAAA" | "AAAA-MM-DD[ HH:MM:SS]" -> "AAAA-MM-DD"
  if (!v) return null;
  const s = String(v).trim();
  let m = s.match(/^(\d{2})\/(\d{2})\/(\d{4})/);
  if (m) return `${m[3]}-${m[2]}-${m[1]}`;
  m = s.match(/^(\d{4}-\d{2}-\d{2})/);
  return m ? m[1] : null;
}
function fechaHora(v) {                          // "AAAA-MM-DD HH:MM:SS" (hora argentina) -> timestamp sin zona
  if (!v) return null;
  const s = String(v).trim();
  return /^\d{4}-\d{2}-\d{2}( \d{2}:\d{2}(:\d{2})?)?$/.test(s) ? s : fecha(s);
}
const txt = v => (v === null || v === undefined || v === '' ? null : String(v));
const bool = v => (v === true || v === false ? v : null);   // sin Interbanking viene null: no es "no acreditada"

export const normalizar = {
  liquidaciones: l => ({
    id: txt(l.id), fecha: fecha(l.fecha), marca: txt(l.marca), tarjeta: txt(l.tarjeta), comercio: txt(l.comercio),
    provincia: txt(l.provincia), banco: txt(l.banco), establecimiento: txt(l.establecimiento), tipo: txt(l.tipo), numero: txt(l.numero),
    facturado_debito: num(l.facturado_debito), facturado_credito: num(l.facturado_credito),
    facturado_credito_cuotas: num(l.facturado_credito_cuotas), facturado_descontado: num(l.facturado_descontado),
    facturado_otro: num(l.facturado_otro), total_facturado: num(l.total_facturado),
    descontado_arancel: num(l.descontado_arancel), descontado_promocion: num(l.descontado_promocion),
    descontado_impuesto: num(l.descontado_impuesto), descontado_cuota: num(l.descontado_cuota),
    descontado_adelanto: num(l.descontado_adelanto), descontado_otro: num(l.descontado_otro),
    total_descontado: num(l.total_descontado), total_acreditado: num(l.total_acreditado),
    acreditada: bool(l.acreditada), detalle: l.detalle && typeof l.detalle === 'object' ? l.detalle : null,
  }),
  impuestos: l => ({
    id: txt(l.id), fecha: fecha(l.fecha), marca: txt(l.marca), tarjeta: txt(l.tarjeta), establecimiento: txt(l.establecimiento),
    tipo: txt(l.tipo), numero: txt(l.numero),
    iva_105: num(l.impuesto_iva_105), iva_21: num(l.impuesto_iva_21), iva: num(l.imp_iva), impuesto_otros: num(l.impuesto_otros),
    total_impuestos: num(l.total_impuestos), ret_iva: num(l.retencion_iva), ret_iibb: num(l.retencion_iibb),
    ret_ganancias: num(l.retencion_ganancias), ret_otros: num(l.retencion_otros), total_retenciones: num(l.total_retenciones),
    per_iva: num(l.percepcion_iva), per_iibb: num(l.percepcion_iibb), per_ganancias: num(l.percepcion_ganancias),
    per_otros: num(l.percepcion_otros), total_percepciones: num(l.total_percepciones),
    detalle: Array.isArray(l.detalle) ? l.detalle : null,
  }),
  operaciones: o => ({
    id: txt(o.id), fecha_venta: fechaHora(o.fecha_venta), fecha_presentacion: fecha(o.fecha_presentacion), fecha_pago: fecha(o.fecha_pago),
    marca: txt(o.marca), tarjeta: txt(o.tarjeta), establecimiento: txt(o.establecimiento), terminal: txt(o.terminal), lote: txt(o.lote),
    comprobante: txt(o.comprobante), cuotas: Number.isInteger(+o.cuotas) && o.cuotas !== '' && o.cuotas != null ? +o.cuotas : null,
    importe: num(o.importe), arancel: num(o.arancel), autorizacion: txt(o.autorizacion), plan: txt(o.plan), billetera: txt(o.billetera),
    nro_liquidacion: txt(o.nro_liquidacion), liquidacion_id: txt(o.liquidaciones_id), acreditada: bool(o.acreditada),
  }),
  calendario: d => ({ fecha: fecha(d.fecha), vendido: num(d.vendido), acreditado: num(d.acreditado) }),
  rechazos: r => ({
    id: txt(r.id), fecha: fecha(r.fecha), marca: txt(r.marca), tarjeta: txt(r.tarjeta), establecimiento: txt(r.establecimiento),
    motivo: txt(r.motivo), descripcion: txt(r.descripcion), importe: num(r.importe), estado: txt(r.estado), lote: txt(r.lote),
    comprobante: txt(r.comprobante), autorizacion: txt(r.autorizacion), fecha_transferencia: fecha(r.fecha_transferencia),
    fecha_presentacion: fecha(r.fecha_presentacion),
  }),
};

// ---------- cliente de la API ----------
export class DataposCliente {
  constructor(env, fetchFn = fetch) {
    if (!dataposConfigurado(env)) throw new DataposError('Falta configurar la credencial de DATAPOS', 503);
    // en Workers, fetch llamado como método (this.fetch) da "Illegal invocation": se envuelve
    this.env = env; this.fetch = (url, op) => fetchFn(url, op); this.token = null; this.llamadas = 0;
  }

  async pedirToken() {
    const r = await this.fetch(`${BASE}/oauth/access_token`, {
      method: 'POST',
      headers: { 'Authorization': 'Basic ' + btoa(`${this.env.DATAPOS_API_KEY}:${this.env.DATAPOS_API_SECRET}`),
        'Content-Type': 'application/x-www-form-urlencoded', 'Accept': 'application/json' },
      body: 'grant_type=client_credentials',
    });
    this.llamadas++;
    const b = await r.json().catch(() => ({}));
    if (!r.ok || !b.access_token) throw new DataposError(`DATAPOS no dio el token (${r.status} ${b.error_description || b.error || ''})`.trim(), r.status === 400 ? 401 : 502);
    this.token = b.access_token;
  }

  async get(ruta, params = {}, reintento = true) {
    if (!this.token) await this.pedirToken();
    const q = new URLSearchParams(Object.entries(params).filter(([, v]) => v !== undefined && v !== null && v !== ''));
    const r = await this.fetch(`${BASE}${ruta}?${q}`, { headers: { 'X-Auth-Token': this.token, 'Accept': 'application/json' } });
    this.llamadas++;
    if (r.status === 401 && reintento) { this.token = null; return this.get(ruta, params, false); }   // venció: token nuevo, una vez
    const b = await r.json().catch(() => null);
    if (!r.ok || b === null) throw new DataposError(`DATAPOS ${ruta}: ${r.status} ${(b && (b.error_description || b.error)) || ''}`.trim());
    return b;
  }

  // listado paginado: junta todas las páginas de "clave" hasta llegar a "total"
  async todo(ruta, params, clave) {
    const filas = [];
    for (let pagina = 1; pagina <= MAX_PAGINAS; pagina++) {
      const b = await this.get(ruta, { ...params, reg_pagina: POR_PAGINA, pagina });
      const lote = Array.isArray(b[clave]) ? b[clave] : [];
      filas.push(...lote);
      const total = num(b.total);
      if (!lote.length || lote.length < POR_PAGINA || (total !== null && filas.length >= total)) return filas;
    }
    throw new DataposError(`DATAPOS ${ruta}: más de ${MAX_PAGINAS * POR_PAGINA} registros; achicá el rango de fechas`);
  }
}

// ---------- fechas ----------
const hoyAR = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Argentina/Buenos_Aires' }).format(new Date());
function sumarDias(iso, n) {
  const d = new Date(iso + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10);
}
function meses(desde, hasta) {                   // ["2026-11", "2026-12", ...]
  const out = []; let [a, m] = desde.slice(0, 7).split('-').map(Number);
  const [ah, mh] = hasta.slice(0, 7).split('-').map(Number);
  while (a < ah || (a === ah && m <= mh)) { out.push(`${a}-${String(m).padStart(2, '0')}`); if (++m > 12) { m = 1; a++; } }
  return out;
}
const FECHA_OK = /^\d{4}-\d{2}-\d{2}$/;

// Rango por defecto: los últimos 45 días (las liquidaciones de crédito tardan; así se actualiza lo que cambie)
// y, para lo que falta cobrar, las ventas con fecha de pago hasta 60 días adelante.
export function rangoSync(p = {}) {
  const hoy = hoyAR();
  const desde = FECHA_OK.test(p.desde || '') ? p.desde : sumarDias(hoy, -45);
  const hasta = FECHA_OK.test(p.hasta || '') ? p.hasta : hoy;
  if (desde > hasta) throw new DataposError('La fecha desde es posterior a hasta', 400);
  if ((new Date(hasta) - new Date(desde)) / 864e5 > 120) throw new DataposError('El rango máximo es de 120 días', 400);
  return { desde, hasta, futuro: sumarDias(hoy, 60), hoy };
}

// Trae todo de la API y lo guarda. "guardar(tipo, filas)" escribe en la base (el Worker le pasa datapos_guardar).
export async function sincronizar(env, guardar, p = {}, fetchFn = fetch) {
  const c = new DataposCliente(env, fetchFn);
  const { desde, hasta, futuro } = rangoSync(p);
  const cant = {};

  const guardarTodo = async (tipo, crudas) => {
    const filas = crudas.map(normalizar[tipo]).filter(f => (tipo === 'calendario' ? f.fecha : f.id));
    for (let i = 0; i < filas.length; i += PARTE) await guardar(tipo, filas.slice(i, i + PARTE));
    cant[tipo] = filas.length;
  };

  // 1. liquidaciones con el detalle de ventas y descuentos (por fecha de pago)
  await guardarTodo('liquidaciones', await c.todo('/v1/liquidaciones', { fecha_desde: desde, fecha_hasta: hasta, detalle: 'true' }, 'liquidaciones'));
  // 2. impuestos, retenciones y percepciones de esas liquidaciones, con su detalle (jurisdicción, SIRTAC)
  await guardarTodo('impuestos', await c.todo('/v1/impuestos', { fecha_desde: desde, fecha_hasta: hasta, detalle: 'true' }, 'liquidaciones'));
  // 3. ventas: las del período (por fecha de venta) y las que se cobran de acá a 60 días (por fecha de pago)
  const ventas = await c.todo('/v1/operaciones', { fecha_desde: desde, fecha_hasta: hasta, campo_fecha: 'fecha_venta' }, 'operaciones');
  const aCobrar = await c.todo('/v1/operaciones', { fecha_desde: sumarDias(hasta, 1), fecha_hasta: futuro, campo_fecha: 'fecha_pago' }, 'operaciones');
  const unicas = new Map([...ventas, ...aCobrar].map(o => [String(o.id), o]));
  await guardarTodo('operaciones', [...unicas.values()]);
  // 4. calendario de vendido y acreditado, mes por mes (incluye los meses futuros con acreditaciones)
  const dias = [];
  for (const mes of meses(desde, futuro)) {
    const b = await c.get('/v1/calendario', { fecha: mes });
    if (Array.isArray(b)) dias.push(...b);
  }
  await guardarTodo('calendario', dias);
  // 5. contracargos, rechazos, devoluciones y ajustes
  await guardarTodo('rechazos', await c.todo('/v1/rechazos', { fecha_desde: desde, fecha_hasta: hasta }, 'operaciones'));

  return { desde, hasta, futuro, cantidades: cant, llamadas: c.llamadas };
}
