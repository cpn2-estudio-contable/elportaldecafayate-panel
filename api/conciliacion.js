// Conciliación de tarjetas por turno: consulta las operaciones a DATAPOS en vivo, las suma por turno y devuelve SÓLO TOTALES
// para guardar (db/22_conciliacion_tarjetas.sql). El detalle se muestra a pedido y no se guarda.
import { DataposCliente, DataposError, num, fecha } from './datapos.js';

const MARCA = { FIRSTDATA: 'FISERV' };                              // misma procesadora con dos nombres
const hora = o => { const m = String(o.fecha_venta || '').match(/^\d{4}-\d{2}-\d{2} (\d{2}:\d{2}:\d{2})$/); return m && m[1] !== '00:00:00' ? m[1] : null; };
// Payway manda las extracciones de efectivo sin hora y sin terminal
const esExtraccion = o => o.marca === 'PRISMA' && !o.terminal && !hora(o);
const r2 = n => Math.round(n * 100) / 100;
const dias = (d, h) => { const out = []; for (let x = new Date(d + 'T12:00:00Z'); x.toISOString().slice(0, 10) <= h; x.setUTCDate(x.getUTCDate() + 1)) out.push(x.toISOString().slice(0, 10)); return out; };

// ventanas: [{franja, desde, hasta, fecha}] pegadas y en orden. Las fechas "AAAA-MM-DD HH:MM:SS" se comparan como texto.
export function sumarTurnos(ops, ventanas) {
  const T = ventanas.map(v => ({ franja: v.franja, desde: v.desde, hasta: v.hasta, total: 0, cantidad: 0, arancel: 0, ajustes: 0, m: {} }));
  // sólo los días calendario completos: el primero (22 a 24 h) es del día anterior
  const D = Object.fromEntries([...new Set(ventanas.map(v => v.fecha))].map(f => [f, { fecha: f, extracciones: 0, sin_hora: 0, sin_hora_cant: 0 }]));
  for (const o of ops) {
    const imp = num(o.importe); if (!imp) continue;
    if (!hora(o)) {
      const d = D[fecha(o.fecha_venta)]; if (!d || imp < 0) continue;
      if (esExtraccion(o)) d.extracciones += imp; else { d.sin_hora += imp; d.sin_hora_cant++; }
      continue;
    }
    const t = T.find(v => o.fecha_venta >= v.desde && o.fecha_venta < v.hasta); if (!t) continue;
    if (imp < 0) { t.ajustes += imp; continue; }                    // devoluciones y ajustes: no son ventas del turno
    const k = MARCA[o.marca] || o.marca || 'OTRA', m = t.m[k] || (t.m[k] = { marca: k, total: 0, cantidad: 0 });
    t.total += imp; t.cantidad++; t.arancel += num(o.arancel) || 0; m.total += imp; m.cantidad++;
  }
  return {
    turnos: T.map(({ m, ...t }) => ({ ...t, total: r2(t.total), arancel: r2(t.arancel), ajustes: r2(t.ajustes),
      marcas: Object.values(m).map(x => ({ ...x, total: r2(x.total) })).sort((a, b) => b.total - a.total) })),
    dias: Object.values(D).map(d => ({ ...d, extracciones: r2(d.extracciones), sin_hora: r2(d.sin_hora) })),
  };
}

const rango = v => ({ fecha_desde: v[0].desde, fecha_hasta: v[v.length - 1].hasta, campo_fecha: 'fecha_venta' });

export async function totalesPorTurno(env, ventanas, fetchFn) {
  if (!ventanas.length) return { turnos: [], dias: [] };
  return sumarTurnos(await new DataposCliente(env, fetchFn).todo('/v1/operaciones', rango(ventanas), 'operaciones'), ventanas);
}

// transferencias y QR (sin Mercado Pago, que va a su propia cuenta) netas de arancel, por día de acreditación
export async function totalesAcreditados(env, desde, hasta, fetchFn) {
  const c = new DataposCliente(env, fetchFn), P = Object.fromEntries(dias(desde, hasta).map(f => [f, 0]));
  for (const marca of ['PRISMA-TRANSFERENCIA', 'FISERV-TRANSFERENCIA'])
    for (const o of await c.todo('/v1/operaciones', { fecha_desde: desde, fecha_hasta: hasta, campo_fecha: 'fecha_pago', marca }, 'operaciones')) {
      const f = fecha(o.fecha_pago); if (f in P) P[f] += (num(o.importe) || 0) - (num(o.arancel) || 0);
    }
  return { pagos: Object.entries(P).map(([f, t]) => ({ fecha: f, transferencias_neto: r2(t) })) };
}

// detalle de un turno, en vivo (no se guarda): sus operaciones y las del mismo día que vinieron sin hora
export async function operacionesTurno(env, v, fetchFn) {
  const c = new DataposCliente(env, fetchFn), dia = v.desde.slice(0, 10), fin = v.hasta.slice(0, 10);
  const ver = o => ({ fecha: o.fecha_venta, marca: MARCA[o.marca] || o.marca, tarjeta: o.tarjeta, billetera: o.billetera || '', lote: o.lote && o.lote !== '0' ? o.lote : '',
    comprobante: o.comprobante || '', tarj: o.tarjeta_nro && o.tarjeta_nro !== '0000' ? o.tarjeta_nro : '', terminal: o.terminal || '', importe: num(o.importe), extraccion: esExtraccion(o) });
  const ops = await c.todo('/v1/operaciones', { fecha_desde: `${dia} 00:00:00`, fecha_hasta: v.hasta, campo_fecha: 'fecha_venta' }, 'operaciones');
  return { operaciones: ops.filter(o => hora(o) && o.fecha_venta >= v.desde && o.fecha_venta < v.hasta).map(ver).sort((a, b) => (a.fecha < b.fecha ? -1 : 1)),
    sin_hora: ops.filter(o => !hora(o) && [dia, fin].includes(fecha(o.fecha_venta))).map(ver) };
}

export { DataposError };
