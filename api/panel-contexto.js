// Arma el contexto del asistente a partir de api_datos(anio, mes): datos crudos compactos +
// indicadores ya calculados en el servidor (así el modelo no tiene que sumar cientos de filas).

const MESES = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];
const n = v => Number(v) || 0;
const $ar = v => (n(v) < 0 ? '-' : '') + '$ ' + Math.abs(n(v)).toLocaleString('es-AR', { maximumFractionDigits: 0 });
const pct = (a, b) => (n(b) ? (100 * n(a) / n(b)).toLocaleString('es-AR', { maximumFractionDigits: 1 }) + '%' : 's/d');
const limpio = s => String(s ?? '').replace(/[;\n\r<>]/g, ' ').trim();

export const nombreMes = m => MESES[m - 1] || String(m);

export function armarContexto(d, anio, mes) {
  d = d || {};
  const cf = Array.isArray(d.cf) ? d.cf : [], mov = Array.isArray(d.mov) ? d.mov : [];
  const fila = nombre => cf.find(r => String(r.c).toUpperCase() === nombre);
  const out = [];

  // ---- Indicadores calculados ----
  const ing = fila('TOTAL INGRESOS'), egr = fila('TOTAL EGRESOS'), res = fila('RESULTADO OPERATIVO');
  const sIni = fila('SALDO INICIAL CAJA/BANCOS'), sFin = fila('SALDO FINAL CAJA/BANCOS'), fin = fila('MOVIMIENTOS FINANCIEROS');
  const comb = cf.find(r => /^compra combustible/i.test(r.c));
  const ind = [];
  if (ing && egr) {
    ind.push(`Ingresos del mes: ${$ar(ing.t)} | Egresos: ${$ar(egr.t)} | Resultado operativo: ${$ar(res ? res.t : n(ing.t) + n(egr.t))} (margen ${pct(res ? res.t : 0, ing.t)} sobre ingresos)`);
    if (comb) ind.push(`Compra de combustible = ${pct(-n(comb.t), ing.t)} de los ingresos y ${pct(comb.t, egr.t)} de los egresos`);
  }
  if (sIni && sFin) ind.push(`Saldo caja/bancos: inicial ${$ar(sIni.t)} -> final ${$ar(sFin.t)} (variación ${$ar(n(sFin.t) - n(sIni.t))})`);
  if (fin) ind.push(`Movimientos financieros netos (préstamos, retiros de socios): ${$ar(fin.t)}`);
  if (res && Array.isArray(res.w)) ind.push('Resultado operativo por semana: ' + res.w.map((v, i) => `S${i + 1} ${$ar(v)}`).join(' | '));
  const ppto = d.ppto || {};
  if (Array.isArray(ppto.INGRESOS) && Array.isArray(ppto.EGRESOS)) {
    const pi = ppto.INGRESOS[mes - 1], pe = ppto.EGRESOS[mes - 1];
    if (pi != null && ing) ind.push(`Presupuesto ${nombreMes(mes)}: ingresos ${$ar(pi)} (real ${pct(ing.t, pi)} del presupuesto) | egresos ${$ar(pe)} (real ${pct(-n(egr && egr.t), pe)})`);
    const ti = ppto.INGRESOS.reduce((a, b) => a + n(b), 0), te = ppto.EGRESOS.reduce((a, b) => a + n(b), 0);
    ind.push(`Presupuesto anual ${anio}: ingresos ${$ar(ti)} | egresos ${$ar(te)} | resultado presupuestado ${$ar(ti - te)}`);
  }
  if (mov.length) {
    const sum = (key) => {
      const m = new Map();
      for (const x of mov) { const k = limpio(x[key]) || '(sin dato)'; const v = m.get(k) || { n: 0, i: 0 }; v.n++; v.i += n(x.i); m.set(k, v); }
      return [...m].sort((a, b) => a[1].i - b[1].i).map(([k, v]) => `${k}: ${$ar(v.i)} (${v.n} mov.)`).join(' | ');
    };
    const ingM = mov.filter(x => n(x.i) > 0).reduce((a, x) => a + n(x.i), 0), egM = mov.filter(x => n(x.i) < 0).reduce((a, x) => a + n(x.i), 0);
    ind.push(`Movimientos de caja cargados: ${mov.length} | entradas ${$ar(ingM)} | salidas ${$ar(egM)} | neto ${$ar(ingM + egM)}`);
    ind.push('Movimientos por categoría: ' + sum('cat'));
    ind.push('Movimientos por caja/fuente: ' + sum('src'));
    ind.push('Movimientos por imputación: ' + sum('imp'));
    const top = mov.filter(x => n(x.i) < 0).sort((a, b) => n(a.i) - n(b.i)).slice(0, 10);
    ind.push('10 mayores salidas: ' + top.map(x => `${x.d} ${limpio(x.c)} ${$ar(x.i)}`).join(' | '));
  }
  out.push(ind.length ? '## Indicadores calculados por el sistema (son los números oficiales que se ven en pantalla: usalos tal cual, sin recalcularlos ni ponerlos en duda)\n- ' + ind.join('\n- ')
    : `No hay datos cargados en el tablero para ${nombreMes(mes)} ${anio}.`);

  // ---- Panel: Cash flow semanal ----
  if (cf.length) {
    const nSem = Math.max(...cf.map(r => (Array.isArray(r.w) ? r.w.length : 0)));
    out.push(`## Panel "Cash flow semanal" de ${nombreMes(mes)} ${anio} (columnas: concepto;origen;total;${[...Array(nSem)].map((_, i) => 'S' + (i + 1)).join(';')})\n` +
      cf.map(r => [limpio(r.c), limpio(r.f), n(r.t), ...(r.w || []).map(n)].join(';')).join('\n'));
  }
  // ---- Panel: Presupuesto ----
  if (ppto.INGRESOS || ppto.EGRESOS)
    out.push(`## Panel "Presupuesto ${anio}" (12 valores, enero a diciembre)\nINGRESOS;${(ppto.INGRESOS || []).map(n).join(';')}\nEGRESOS;${(ppto.EGRESOS || []).map(n).join(';')}`);
  // ---- Panel: Conceptos mensuales (estructura de gastos / impuestos) ----
  if (d.cat && Object.keys(d.cat).length)
    out.push(`## Panel "Conceptos mensuales ${anio}" (estructura de gastos, ventas e impuestos; 12 valores enero a diciembre)\n` +
      Object.entries(d.cat).map(([k, v]) => `${limpio(k)};${(v || []).map(n).join(';')}`).join('\n'));
  // ---- Panel: Cobertura por fuente ----
  if (d.src && Object.keys(d.src).length) {
    const fuentes = [...new Set(Object.values(d.src).flatMap(o => Object.keys(o || {})))];
    out.push(`## Panel "Cobertura por fuente" ${anio} (por mes; columnas: mes;${fuentes.join(';')})\n` +
      Object.entries(d.src).sort((a, b) => +a[0] - +b[0]).map(([m, o]) => `${nombreMes(+m)};${fuentes.map(f => ((o || {})[f] == null ? '' : n(o[f]))).join(';')}`).join('\n'));
  }
  // ---- Panel: Movimientos ----
  if (mov.length)
    out.push(`## Panel "Movimientos" de ${nombreMes(mes)} ${anio} (columnas: fecha;importe;concepto;imputación;categoría;caja/fuente) — negativo = egreso\n` +
      mov.map(x => [x.d, n(x.i), limpio(x.c), limpio(x.imp), limpio(x.cat), limpio(x.src)].join(';')).join('\n'));

  return `<datos_tablero periodo="${nombreMes(mes)} ${anio}">\n${out.join('\n\n')}\n</datos_tablero>`;
}
