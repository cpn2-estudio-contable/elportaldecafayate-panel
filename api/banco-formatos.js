// Lectores fijos de los Excel de cada banco (CPN² · El Portal de Cafayate). Sin IA: cada banco baja siempre el mismo formato.
//   Banco Macro  (cuenta principal): "Últimos Movimientos" de Macro Empresas (.xls). Fecha | Nro. de Referencia | Causal | Concepto | Importe | Saldo
//                el saldo es el de DESPUÉS de cada movimiento; trae número de cuenta y, al pie, el CUIT de la empresa.
//   Banco Nación (secundaria):     "Últimos movimientos" de BNA + Empresas (.xls). Fecha | Comprobante | Concepto | Monto | Saldo
//                ojo: el saldo de cada fila es el de ANTES del movimiento; los importes vienen como texto "$ 1.234,56".
// Los movimientos repetitivos (impuesto al cheque, SIRCREB, IIBB...) se suman por día: se guardan sólo los totales por grupo.
// Lo que no está en las reglas queda "A IDENTIFICAR" para que el usuario lo asigne; las reglas se van ampliando con los datos reales.
import { numero, fecha, resumirDias } from './ia-carga.js';

const norm = t => String(t ?? '').normalize('NFD').replace(/[̀-ͯ]/g, '').toUpperCase().replace(/\s+/g, ' ').trim();
const NOMBRE = { macro: 'Banco Macro', nacion: 'Banco Nación' };

// ---------- reglas de clasificación: [prueba, grupo, subgrupo]. La primera que coincide gana ----------
// c = concepto normalizado, k = código "causal" (sólo Macro), m = importe con signo, propio = el CUIT de la empresa aparece en el concepto
const IMPUESTOS = [
  [x => /25413.*S\/?\s*DB|25413 S\/DEB/.test(x.c), 'impuestos', 'LEY 25413 S/DEBITOS'],
  [x => /25413.*S\/?\s*CR|25413 S\/CRED/.test(x.c), 'impuestos', 'LEY 25413 S/CREDITOS'],
  [x => /SIRCREB/.test(x.c), 'impuestos', 'IIBB SIRCREB'],
  [x => /RET.*(IIBB|ING.*BRUTOS).*TUCUMAN/.test(x.c), 'impuestos', 'IIBB TUCUMAN'],
  [x => /RET.*(IIBB|ING.*BRUTOS)/.test(x.c), 'impuestos', 'IIBB OTRAS'],
  [x => /IVA PERCEPCION|PERCEPCION IVA/.test(x.c), 'impuestos', 'IVA PERCEPCION'],
  [x => /DEBITO FISCAL IVA|\bIVA\b/.test(x.c), 'impuestos', 'IVA'],
];
const REGLAS = {
  macro: [
    ...IMPUESTOS,
    [x => /INTER.*ADEL|INTERES/.test(x.c), 'comisiones_gastos', 'INTERESES DESCUBIERTO'],
    [x => /MANTENIMIENTO/.test(x.c), 'comisiones_gastos', 'MANTENIMIENTO PAQUETE'],
    [x => /COMISION/.test(x.c), 'comisiones_gastos', 'COMISIONES'],
    [x => /DEBITO PRESTAMO/.test(x.c), 'prestamos', 'CUOTA PRESTAMO'],
    [x => /OPERAC PRESTAMO/.test(x.c) && x.m > 0, 'prestamos', 'ACREDITACION PRESTAMO'],
    [x => /REMUNERACION|SUELDO|HABERES/.test(x.c), 'sueldos', ''],
    [x => /DEPOSITO EN EFECTIVO|DEP.*EFECTIVO/.test(x.c), 'depositos_efectivo', ''],
    [x => /TRANSF|TRF|CCERR/.test(x.c) && x.propio && x.m > 0, 'transferencias_recibidas', 'ENTRE CUENTAS PROPIAS'],
    [x => /TRANSF|TRF|CCERR/.test(x.c) && x.propio && x.m < 0, 'transferencias_enviadas', 'ENTRE CUENTAS PROPIAS'],
    [x => /TRANSF|TRF|CCERR/.test(x.c) && x.m > 0, 'transferencias_recibidas', 'DE TERCEROS'],
    [x => /TRANSF|TRF|CCERR/.test(x.c) && x.m < 0, 'transferencias_enviadas', 'A TERCEROS'],
  ],
  nacion: [
    ...IMPUESTOS,
    [x => /DEBIN/.test(x.c) && x.m > 0, 'qr_billeteras', 'DEBIN RED LINK'],
    [x => /TRANSF.*RECIBIDA/.test(x.c), 'transferencias_recibidas', ''],
    [x => /COMISION|MANTENIMIENTO|CARGO/.test(x.c), 'comisiones_gastos', ''],
    [x => /DEP.*EFECTIVO/.test(x.c), 'depositos_efectivo', ''],
    [x => /TRANSF|TRF/.test(x.c) && x.m < 0, 'transferencias_enviadas', ''],
  ],
};

function clasificar(banco, x) {
  for (const [p, grupo, sub] of REGLAS[banco]) if (p(x)) return { grupo, sub };
  return null;
}

// fecha de Excel: texto "15/12/2026", "2026-12-15" o número de serie (46370)
function fechaCelda(v) {
  if (typeof v === 'number' && v > 30000 && v < 80000) {
    const d = new Date(Date.UTC(1899, 11, 30) + Math.round(v) * 86400000);
    return d.toISOString().slice(0, 10);
  }
  return fecha(v);
}

// ¿de qué banco es este Excel? Mira los títulos de las primeras filas
export function detectarBanco(filas) {
  for (let i = 0; i < Math.min(filas.length, 25); i++) {
    const t = filas[i].map(norm);
    if (t.includes('NRO. DE REFERENCIA') && t.includes('CAUSAL') && t.includes('IMPORTE')) return { banco: 'macro', encabezado: i };
    if (t[0] === 'FECHA' && t.includes('COMPROBANTE') && t.includes('MONTO') && t.includes('SALDO')) return { banco: 'nacion', encabezado: i };
  }
  if (filas.slice(0, 5).some(f => f.some(c => /^BANCO NACION/.test(norm(c))))) return { banco: 'nacion', encabezado: null };
  return null;
}

// Lee el Excel con el formato fijo del banco. Devuelve null si no es ninguno de los formatos conocidos (entonces lo intenta la IA).
export function leerFormatoBanco(filas, hoy) {
  const det = detectarBanco(filas);
  if (!det) return null;
  const { banco } = det;
  if (det.encabezado == null) return { banco, lectura: invalido(banco, 'Es un Excel de Banco Nación pero no tiene la tabla de movimientos (Fecha, Comprobante, Concepto, Monto, Saldo).') };
  const h = filas[det.encabezado].map(norm), col = n => h.indexOf(n);
  const C = banco === 'macro'
    ? { fecha: col('FECHA'), ref: col('NRO. DE REFERENCIA'), causal: col('CAUSAL'), concepto: col('CONCEPTO'), importe: col('IMPORTE'), saldo: col('SALDO') }
    : { fecha: col('FECHA'), ref: col('COMPROBANTE'), concepto: col('CONCEPTO'), importe: col('MONTO'), saldo: col('SALDO') };

  // datos de la cabecera y el pie (número de cuenta, CUIT de la empresa)
  let cuenta = null, cuit = null;
  for (const f of filas) {
    const t = f.map(c => String(c ?? '').trim()).filter(Boolean);
    if (/^N[uú]mero$/i.test(t[0] || '') && t[1]) cuenta = t[1];
    const m = (t[0] || '').match(/^Empresa:\s*(\d{11})/i); if (m) cuit = m[1];
  }

  const movs = [], sinClas = new Map();
  for (let i = det.encabezado + 1; i < filas.length; i++) {
    const f = filas[i], fe = fechaCelda(f[C.fecha]);
    if (!fe) continue;                                   // pie, títulos o filas vacías
    const m = numero(f[C.importe]);
    if (!m) continue;
    let saldo = numero(f[C.saldo]);
    if (banco === 'nacion' && saldo != null) saldo += m; // Nación muestra el saldo de antes del movimiento
    const concepto = String(f[C.concepto] ?? '').trim();
    const x = { c: norm(concepto), k: C.causal >= 0 ? String(f[C.causal] ?? '').trim() : '', m, propio: !!cuit && concepto.includes(cuit) };
    let cl = clasificar(banco, x);
    if (!cl) {
      // a identificar: se agrupa por código causal (Macro) o por concepto sin números (Nación)
      const clave = x.k ? `COD ${x.k}` : x.c.replace(/\d+/g, '#').slice(0, 40);
      cl = { grupo: m > 0 ? 'otros_creditos' : 'otros_debitos', sub: `A IDENTIFICAR ${clave}`.slice(0, 60) };
      const s = sinClas.get(cl.sub) || { texto: x.k ? `Código ${x.k} · ej.: ${concepto}` : concepto, cantidad: 0, importe: 0 };
      s.cantidad++; s.importe += m; sinClas.set(cl.sub, s);
    }
    movs.push({ fecha: fe, monto: Math.round(m * 100) / 100, saldo: saldo == null ? null : Math.round(saldo * 100) / 100, grupo: cl.grupo, sub: cl.sub });
  }
  if (!movs.length) return { banco, lectura: invalido(banco, 'El Excel no tiene movimientos.') };

  // los dos bancos listan del más nuevo al más viejo: se da vuelta para sumar en orden y controlar saldos
  let asc = 0, desc = 0;
  for (let j = 1; j < movs.length; j++) {
    const a = movs[j - 1], b = movs[j];
    if (a.saldo == null || b.saldo == null) continue;
    if (Math.abs(a.saldo + b.monto - b.saldo) < 0.02) asc++;
    if (Math.abs(b.saldo + a.monto - a.saldo) < 0.02) desc++;
  }
  const cron = desc > asc ? [...movs].reverse() : movs;
  const dias = resumirDias(cron);
  const adv = [];
  const roto = cron.length - 1 - Math.max(asc, desc);
  if (roto > 0) adv.push(`En ${roto} movimiento(s) el saldo no sigue al anterior: puede faltar algún movimiento en el Excel.`);

  // qué días conviene guardar: no el de hoy (todavía entran movimientos) ni uno que el banco pudo haber cortado
  const fechas = dias.map(d => d.fecha);
  const cortado = banco === 'nacion' && movs.length >= 100 && fechas.length > 1 ? fechas[0] : null;
  for (const d of dias) {
    d.avisos = [];
    if (hoy && d.fecha === hoy) d.avisos.push('Es el día de hoy: todavía pueden entrar movimientos. Cargalo mañana con el día completo.');
    if (d.fecha === cortado) d.avisos.push('Es el día más viejo del Excel y el home banking de Nación muestra una cantidad limitada de movimientos: puede estar incompleto.');
    d.sugerido = !d.avisos.length;
  }
  if (cortado) adv.push(`El Excel de Nación trae ${movs.length} movimientos: el ${cortado.split('-').reverse().join('/')} puede estar incompleto. Para cada día, bajá el Excel filtrando sólo ese día.`);

  return { banco, lectura: {
    es_extracto: true, motivo: '', banco_detectado: banco, cuenta, formato: NOMBRE[banco], leido_sin_ia: true,
    advertencias: adv, dias, sin_clasificar: [...sinClas.values()].map(s => ({ ...s, importe: Math.round(s.importe * 100) / 100 })),
    filas_leidas: movs.length,
  } };
}

function invalido(banco, motivo) {
  return { es_extracto: false, motivo, banco_detectado: banco, cuenta: null, advertencias: [], dias: [], sin_clasificar: [], filas_leidas: 0 };
}
