// Arma el contexto del asistente a partir de api_datos(anio, mes): datos crudos compactos +
// indicadores ya calculados en el servidor (así el modelo no tiene que sumar cientos de filas).

const MESES = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];
const n = v => Number(v) || 0;
const $ar = v => (n(v) < 0 ? '-' : '') + '$ ' + Math.abs(n(v)).toLocaleString('es-AR', { maximumFractionDigits: 0 });
const pct = (a, b) => (n(b) ? (100 * n(a) / n(b)).toLocaleString('es-AR', { maximumFractionDigits: 1 }) + '%' : 's/d');
const limpio = s => String(s ?? '').replace(/[;\n\r<>]/g, ' ').trim();

export const nombreMes = m => MESES[m - 1] || String(m);

export function armarContexto(d, anio, mes, indicadores) {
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

  const bloqueInd = contextoIndicadores(indicadores, anio, mes);
  if (bloqueInd) out.push(bloqueInd);

  return `<datos_tablero periodo="${nombreMes(mes)} ${anio}">\n${out.join('\n\n')}\n</datos_tablero>`;
}

// ---- Panel "Indicadores": pesos constantes (IPC), liquidez de corto plazo y punto de equilibrio en m³ ----
const num = (v, d = 2) => (v == null || v === '' ? 's/d' : Number(v).toLocaleString('es-AR', { maximumFractionDigits: d }));
const pc1 = v => (v == null ? 's/d' : (100 * Number(v)).toLocaleString('es-AR', { maximumFractionDigits: 1 }) + '%');
function semaforo(v, u) {        // u = [rojo debajo de, verde desde]
  if (v == null || !Array.isArray(u)) return '';
  return Number(v) < u[0] ? ' [ROJO]' : Number(v) >= u[1] ? ' [VERDE]' : ' [AMARILLO]';
}

export function contextoIndicadores(ind, anio, mes) {
  if (!ind || typeof ind !== 'object') return '';
  const U = ind.umbrales || {}, L = (ind.liquidez || {}).actual || {}, E = (ind.equilibrio || {}).actual || {};
  const base = ind.ipc && ind.ipc.base, out = [];
  out.push(`## Panel "Indicadores" de ${nombreMes(mes)} ${anio} (calculados por el sistema: usalos tal cual)`);

  // Pesos constantes
  const ipcMes = ((ind.ipc || {}).meses || []).find(x => x.mes === mes) || {};
  out.push('### Pesos constantes (ajuste por IPC)\n' + (base
    ? `- Todo está en pesos; para comparar meses se lleva cada mes a ${limpio(base.texto)} con el IPC del INDEC: importe del mes × (IPC ${nombreMes(base.mes)} / IPC del mes).\n` +
      `- Inflación del mes: ${pc1(ipcMes.variacion)} | acumulada del año: ${pc1(ipcMes.acumulada)}\n` +
      '- Evolución mensual (mes;ingresos;egresos;resultado nominal;resultado en pesos constantes;real o presupuesto):\n' +
      (ind.evolucion || []).map(x => `${nombreMes(x.mes)};${$ar(x.ingresos)};${$ar(x.egresos)};${$ar(x.resultado)};${x.resultado_const == null ? 's/d' : $ar(x.resultado_const)};${x.real ? 'real' : 'presupuesto'}`).join('\n')
    : '- Todavía no hay IPC cargado: los importes se muestran en pesos corrientes (sin ajustar por inflación).'));

  // Liquidez
  const rub = Array.isArray(L.rubros) ? L.rubros : [];
  out.push('### Liquidez de corto plazo (activo corriente vs pasivo corriente al cierre del mes)\n' +
    (L.dias_caja != null ? `- Días de caja (caja y bancos / egreso diario promedio): ${num(L.dias_caja, 1)} días${semaforo(L.dias_caja, U.dias_caja)} (egreso diario ${$ar(L.egreso_diario)})\n` : '') +
    (L.completo
      ? `- Activo corriente ${$ar(L.activo_corriente)} (disponible ${$ar(L.disponible)}, créditos ${$ar(L.creditos)}, stock ${$ar(L.inventario)}) | Pasivo corriente ${$ar(L.pasivo_corriente)}\n` +
        `- Liquidez corriente (AC/PC): ${num(L.liquidez_corriente)}${semaforo(L.liquidez_corriente, U.liquidez_corriente)} | Prueba ácida ((AC − stock)/PC): ${num(L.prueba_acida)}${semaforo(L.prueba_acida, U.prueba_acida)} | ` +
        `Liquidez inmediata (caja/PC): ${num(L.liquidez_inmediata)}${semaforo(L.liquidez_inmediata, U.liquidez_inmediata)} | Capital de trabajo (AC − PC): ${$ar(L.capital_trabajo)}\n` +
        '- Composición (lado;rubro;importe): ' + rub.map(r => `${r.lado};${limpio(r.nombre)};${$ar(r.importe)}${r.automatico ? ' (automático)' : ''}`).join(' | ')
      : '- Falta cargar las deudas y créditos al cierre del mes (Refinor, SSR, préstamos, tarjetas a acreditar, stock): sin eso no se calculan liquidez corriente, prueba ácida ni capital de trabajo. ' +
        (L.hay_cash_flow ? 'Hoy sólo se conoce la caja: ' + $ar(L.disponible) : 'Tampoco está cargado el cash flow del mes.')));
  const serieL = ((ind.liquidez || {}).meses || []).filter(x => x.completo);
  if (serieL.length > 1) out.push('- Liquidez corriente por mes: ' + serieL.map(x => `${nombreMes(x.mes)} ${num(x.liquidez_corriente)}`).join(' | '));

  // Punto de equilibrio
  const lin = Array.isArray(E.lineas) ? E.lineas : [];
  out.push('### Punto de equilibrio en m³\n' + (E.hay_volumen
    ? `- Vendido: ${num(E.m3, 1)} m³ (${num(E.m3_dia)} m³ por día) | precio promedio ${$ar(E.precio_m3)}/m³ | costo de compra ${$ar(E.costo_m3)}/m³ | margen bruto ${$ar(E.margen_bruto_m3)}/m³\n` +
      `- Otros costos variables (comisiones, impuestos sobre ventas, flete): ${$ar(E.variables_otros)} = ${$ar(E.variables_otros_m3)}/m³\n` +
      `- Margen de contribución: ${$ar(E.margen_contribucion_m3)} por m³ (${pc1(E.margen_contribucion_pct)} de la venta)\n` +
      `- Costos fijos del mes ${$ar(E.costos_fijos)} − margen de tienda/lubricantes ${$ar(E.otro_margen)} = fijos netos ${$ar(E.costos_fijos_netos)} | servicio de deuda (cuotas de préstamos) ${$ar(E.servicio_deuda)}\n` +
      `- PUNTO DE EQUILIBRIO operativo: ${num(E.pe_m3, 1)} m³ (${num(E.pe_m3_dia)} m³ por día, ${$ar(E.pe_pesos)} de venta) = fijos netos / margen de contribución por m³\n` +
      `- PUNTO DE EQUILIBRIO con deuda: ${num(E.pe_m3_con_deuda, 1)} m³ (${num(E.pe_m3_dia_con_deuda)} m³ por día, ${$ar(E.pe_pesos_con_deuda)} de venta)\n` +
      `- Margen de seguridad: ${pc1(E.margen_seguridad)}${semaforo(E.margen_seguridad, U.margen_seguridad)} operativo | ${pc1(E.margen_seguridad_con_deuda)}${semaforo(E.margen_seguridad_con_deuda, U.margen_seguridad)} con deuda (cuánto pueden caer las ventas antes de perder plata)\n` +
      '- Por producto (producto;m³;margen por m³): ' + (E.productos || []).map(x => `${limpio(x.producto)};${num(x.m3, 1)};${$ar(x.margen_m3)}`).join(' | ')
    : '- Falta cargar los m³ vendidos del mes por producto, con su venta y su costo de compra: sin eso no se calcula el punto de equilibrio. ' +
      (E.hay_cash_flow ? `Lo que ya se sabe: costos fijos del mes ${$ar(E.costos_fijos)} y servicio de deuda ${$ar(E.servicio_deuda)}.` : 'Tampoco está cargado el cash flow del mes.')) +
    (lin.length ? '\n- Costos que entran en el cálculo (línea del cash flow;tratamiento;importe): ' + lin.map(x => `${limpio(x.linea)};${x.comportamiento};${$ar(x.importe)}`).join(' | ') : ''));
  const serieE = ((ind.equilibrio || {}).meses || []).filter(x => x.completo);
  if (serieE.length > 1) out.push('- Punto de equilibrio por mes (mes;vendido m³;equilibrio m³): ' + serieE.map(x => `${nombreMes(x.mes)};${num(x.m3, 1)};${num(x.pe_m3, 1)}`).join(' | '));

  // Ciclo de caja y cobertura de cuotas
  const K = (ind.ciclo || {}).actual || {};
  const dd = v => v != null ? num(v, 1) + ' días' : 's/d';
  out.push('### Ciclo de caja y cobertura de cuotas\n' + (K.ciclo_caja != null
    ? `- Días de pago a Refinor y SSR (deuda con proveedores de combustible / costo diario del combustible): ${$ar(K.deuda_combustible)} / ${$ar(K.costo_diario)} = ${dd(K.dias_pago)}\n` +
      `- Días de cobro (tarjetas, QR y remitos a cobrar / cobranza diaria con demora): ${$ar(K.a_cobrar)} / ${$ar(K.cobro_diario)} = ${dd(K.dias_cobro)}\n` +
      `- Días de stock (combustible en tanques / costo diario): ${$ar(K.stock_combustible)} / ${$ar(K.costo_diario)} = ${dd(K.dias_stock)}\n` +
      `- Ciclo de caja (stock + cobro − pago): ${dd(K.ciclo_caja)}. Positivo: días que el negocio financia con caja propia (cada día equivale a unos ${$ar(K.costo_diario)}); negativo: lo financian los proveedores.\n` +
      `- Base del costo diario: ${K.base_costo === 'volumen' ? 'costo de compra de los m³ vendidos' : 'lo pagado en Compra combustible (faltan los m³)'}`
    : '- Falta cargar las deudas y créditos al cierre del mes: sin eso no se calculan los días de pago, cobro y stock ni el ciclo de caja.') +
    (K.cobertura_cuotas != null
      ? `\n- Cobertura de cuotas (resultado operativo del cash flow / cuotas de préstamos pagadas): ${$ar(K.resultado_operativo)} / ${$ar(K.cuotas)} = ${num(K.cobertura_cuotas)} veces${semaforo(K.cobertura_cuotas, U.cobertura_cuotas)}. ` +
        `Sin las inversiones del mes (${$ar(K.inversiones)}): ${num(K.cobertura_sin_inversiones)} veces. Menos de 1 = las cuotas no se pagan con lo que genera la operación.`
      : (K.hay_cash_flow ? '\n- Cobertura de cuotas: no hubo cuotas de préstamos pagadas en el mes.' : '')));
  const serieK = ((ind.ciclo || {}).meses || []).filter(x => x.ciclo_caja != null);
  if (serieK.length > 1) out.push('- Ciclo de caja por mes (mes;stock;cobro;pago;ciclo en días): ' + serieK.map(x => `${nombreMes(x.mes)};${num(x.dias_stock, 1)};${num(x.dias_cobro, 1)};${num(x.dias_pago, 1)};${num(x.ciclo_caja, 1)}`).join(' | '));

  // Rentabilidad después de impuestos (base consolidada de movimientos, lo cobrado y pagado en el mes)
  const R = (ind.resultado || {}).actual || {};
  out.push('### Rentabilidad antes y después de impuestos\n' + (R.hay_datos
    ? `- Ventas ${$ar(R.ventas)} − costos ${$ar(R.costos)} = resultado antes de impuestos ${$ar(R.resultado_antes_imp)} (${pc1(R.rentabilidad_antes_imp)} de las ventas)\n` +
      `- Impuestos ${$ar(R.impuestos)} (presión fiscal ${pc1(R.presion_fiscal)}: ` + (R.detalle_impuestos || []).map(x => `${limpio(x.imputacion)} ${$ar(x.importe)}`).join(', ') + ')\n' +
      `- Resultado después de impuestos ${$ar(R.resultado_despues_imp)} = rentabilidad después de impuestos ${pc1(R.rentabilidad_despues_imp)}` +
      (R.resultado_m3 != null ? ` (${$ar(R.resultado_m3)} por m³)` : '') + '\n' +
      `- Inversiones del mes ${$ar(R.inversiones)} → resultado después de inversiones ${$ar(R.resultado_despues_inversion)} (${pc1(R.rentabilidad_despues_inversion)})\n` +
      `- Préstamos, cuotas y movimientos con socios NO son ventas ni costos: neto financiero del mes ${$ar(R.financiero_neto)}. ` +
      'Por eso puede diferir de MVM, que suma los préstamos no bancarios como ingreso y las cuotas y devoluciones a socios como costo fijo.'
    : '- No hay movimientos en la base consolidada para este mes.'));
  const serieR = (ind.resultado || {}).meses || [];
  if (serieR.length > 1) out.push('- Rentabilidad por mes (mes;antes de imp.;después de imp.;después de inversiones): ' +
    serieR.map(x => `${nombreMes(x.mes)};${pc1(x.rentabilidad_antes_imp)};${pc1(x.rentabilidad_despues_imp)};${pc1(x.rentabilidad_despues_inversion)}`).join(' | '));

  // Tendencia entre años
  const T = ind.tendencia || {};
  if (Array.isArray(T.anios) && T.anios.length) {
    const sent = { mejora: 'mejora', empeora: 'empeora', estable: 'estable' };
    out.push(`### Tendencia entre años (acumulado de enero a ${nombreMes(mes)} de cada año)\n` +
      T.anios.filter(a => a.meses_con_datos).map(a => {
        const A = a.acumulado || {}, t = a.tendencia || {};
        return `- ${a.anio}: rentabilidad después de impuestos acumulada ${pc1(A.rentabilidad_despues_imp)} (antes de imp. ${pc1(A.rentabilidad_antes_imp)}), ` +
          `promedio mensual ${pc1(a.rentabilidad_promedio)}, m³ ${num(A.m3, 0)} (${A.meses_con_m3} meses con dato)` +
          (t.sentido ? `; recta de tendencia del año: ${sent[t.sentido]} (de ${pc1(t.inicio)} a ${pc1(t.fin)}, ${num((t.pendiente_mensual || 0) * 100, 2)} puntos por mes)` : '');
      }).join('\n') +
      (T.interanual || []).map(x => `\n- ${x.anio} contra ${x.contra}: rentabilidad ${num(x.rentabilidad_dif_pp, 2)} puntos; m³ ${pc1(x.m3_var)} ` +
        `(comparando sólo los ${x.m3_meses_comparados} meses con dato en los dos años)` +
        (x.ventas_reales_var != null ? `; ventas en pesos constantes ${pc1(x.ventas_reales_var)}` : '; ventas en pesos constantes: falta el IPC de esos meses')).join(''));
  }

  const falt = Array.isArray(ind.faltantes) ? ind.faltantes : [];
  out.push('### Datos que faltan cargar (los carga el estudio en Indicadores › Cargar datos)\n' + (falt.length ? falt.map(x => '- ' + limpio(x.texto)).join('\n') : '- Nada: los indicadores del mes están completos.'));
  return out.join('\n');
}
