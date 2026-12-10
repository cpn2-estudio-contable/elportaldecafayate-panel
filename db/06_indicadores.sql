-- CPN² · El Portal de Cafayate · indicadores de gestión
--   1) Pesos constantes: todo en pesos, ajustado por IPC (INDEC) a pesos del mes que se analiza.
--   2) Liquidez de corto plazo: activo corriente vs pasivo corriente (liquidez corriente, prueba ácida,
--      liquidez inmediata, capital de trabajo y días de caja).
--   3) Punto de equilibrio en m³: cuántos m³ hay que vender para cubrir costos fijos y variables
--      (con y sin el servicio de deuda) y margen de seguridad.
-- Migración aditiva (no borra nada). Se corre como portal_owner, después de 05_carga.sql.
-- Lo que hoy no está en la base (IPC, deudas y créditos del mes, m³ vendidos) lo carga el auditor desde el
-- tablero (Indicadores › Cargar datos). Mientras falte, api_indicadores lo informa en "faltantes".

BEGIN;

-- ===================== 1) IPC =====================
CREATE TABLE IF NOT EXISTS ipc_mensual (
  anio int NOT NULL,
  mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  indice numeric(14,4) NOT NULL CHECK (indice > 0),   -- IPC nivel general (INDEC), base dic-2016 = 100
  fuente text NOT NULL DEFAULT 'INDEC · IPC nivel general',
  cargado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (anio, mes)
);

-- coeficiente para llevar pesos de (anio, mes) a pesos de (base_anio, base_mes). NULL si falta alguno de los dos índices.
CREATE OR REPLACE FUNCTION ind_factor(p_anio int, p_mes int, p_base_anio int, p_base_mes int) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT b.indice / m.indice FROM ipc_mensual m, ipc_mensual b
   WHERE m.anio = p_anio AND m.mes = p_mes AND b.anio = p_base_anio AND b.mes = p_base_mes
$f$;

-- ===================== 2) posición de corto plazo =====================
CREATE TABLE IF NOT EXISTS rubros_corto_plazo (
  codigo text PRIMARY KEY,
  nombre text NOT NULL,
  lado text NOT NULL CHECK (lado IN ('activo','pasivo')),
  clase text NOT NULL CHECK (clase IN ('disponible','credito','inventario','otro','proveedor','fiscal','laboral','financiero')),
  ayuda text,
  automatico boolean NOT NULL DEFAULT false,   -- se calcula solo si no se carga a mano
  orden int NOT NULL DEFAULT 100,
  activo boolean NOT NULL DEFAULT true
);
INSERT INTO rubros_corto_plazo(codigo, nombre, lado, clase, automatico, orden, ayuda) VALUES
 ('CAJA_BANCOS',        'Caja y bancos',                                   'activo','disponible', true, 10, 'Sale solo del saldo final del cash flow. Cargalo a mano sólo para corregirlo.'),
 ('PAYWAY_A_COBRAR',    'Tarjetas y QR a acreditar (PAYWAY / Mercado Pago)','activo','credito',   false, 20, 'Ventas con tarjeta y QR del mes que se acreditan el mes siguiente.'),
 ('REMITOS_A_COBRAR',   'Remitos DATANET y cuentas corrientes a cobrar',   'activo','credito',    false, 21, 'Saldo de clientes con remito al cierre del mes.'),
 ('STOCK_COMBUSTIBLE',  'Stock de combustible en tanques (a costo)',        'activo','inventario', false, 30, 'Medición de tanques al cierre × costo de compra.'),
 ('STOCK_TIENDA',       'Mercadería Refishop y lubricantes (a costo)',      'activo','inventario', false, 31, NULL),
 ('SALDOS_FAVOR',       'Saldos a favor impositivos (IVA, IIBB, retenciones)','activo','otro',     false, 40, 'Sólo lo que se puede usar en los próximos 12 meses.'),
 ('OTROS_AC',           'Otros activos corrientes',                         'activo','otro',       false, 49, NULL),
 ('CAJA_NEGATIVA',      'Saldo negativo de caja y bancos (descubierto)',    'pasivo','financiero', true, 50, 'Sale solo cuando el saldo final del cash flow es negativo.'),
 ('DEUDA_REFINOR',      'Deuda con Refinor',                                'pasivo','proveedor',  false, 60, 'Saldo de la cuenta corriente con Refinor al cierre.'),
 ('DEUDA_SSR',          'Deuda con SSR',                                    'pasivo','proveedor',  false, 61, NULL),
 ('OTROS_PROVEEDORES',  'Otros proveedores y servicios a pagar',            'pasivo','proveedor',  false, 62, NULL),
 ('COMISIONES_A_PAGAR', 'Comisiones e impuestos PAYWAY devengados sin pagar','pasivo','proveedor', false, 63, NULL),
 ('SUELDOS_A_PAGAR',    'Sueldos y cargas sociales (F.931) a pagar',        'pasivo','laboral',    false, 70, NULL),
 ('IMPUESTOS_A_PAGAR',  'Impuestos a pagar (IVA, IIBB, Ganancias, planes)', 'pasivo','fiscal',     false, 80, NULL),
 ('PRESTAMO_BANCARIO',  'Préstamos bancarios: cuotas de los próximos 12 meses','pasivo','financiero',false, 90, 'Sólo la parte que vence en los próximos 12 meses.'),
 ('PRESTAMO_NO_BANC',   'Préstamos no bancarios: saldo a devolver en 12 meses','pasivo','financiero',false, 91, NULL),
 ('DESCUBIERTO',        'Acuerdo en cuenta corriente utilizado',            'pasivo','financiero', false, 92, 'No lo cargues si el saldo de caja del cash flow ya es negativo (se cuenta solo).'),
 ('OTROS_PC',           'Otros pasivos corrientes',                         'pasivo','financiero', false, 99, NULL)
ON CONFLICT (codigo) DO NOTHING;

CREATE TABLE IF NOT EXISTS posicion_corto_plazo (
  anio int NOT NULL,
  mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  rubro text NOT NULL REFERENCES rubros_corto_plazo(codigo),
  importe numeric(16,2) NOT NULL CHECK (importe >= 0),   -- saldo al último día del mes
  observacion text,
  cargado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (anio, mes, rubro)
);

-- ===================== 3) volumen vendido (m³) =====================
CREATE TABLE IF NOT EXISTS ventas_volumen (
  anio int NOT NULL,
  mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  producto text NOT NULL,
  m3 numeric(12,3) NOT NULL CHECK (m3 > 0),
  venta numeric(16,2) NOT NULL CHECK (venta >= 0),          -- importe vendido del producto en el mes
  costo_compra numeric(16,2) NOT NULL CHECK (costo_compra >= 0),  -- costo de esos m³ (mismo criterio de IVA que la venta)
  cargado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (anio, mes, producto)
);

-- cómo se trata cada línea del cash flow en el punto de equilibrio (el auditor lo puede cambiar).
-- patron: ILIKE contra el concepto del cash flow ("_" sirve para letras con o sin tilde). Gana el de menor orden.
CREATE TABLE IF NOT EXISTS pe_lineas (
  patron text PRIMARY KEY,
  comportamiento text NOT NULL CHECK (comportamiento IN ('fijo','variable','deuda','otro_margen','excluir')),
  orden int NOT NULL DEFAULT 100,
  nota text
);
INSERT INTO pe_lineas(patron, comportamiento, orden, nota) VALUES
 ('TOTAL%',                    'excluir', 1, 'Totales del cash flow'),
 ('SALDO%',                    'excluir', 2, 'Saldos'),
 ('RESULTADO%',                'excluir', 3, 'Resultados'),
 ('MOVIMIENTOS FINANCIEROS%',  'excluir', 4, 'Subtotal financiero'),
 ('Compra combustible%',       'excluir', 10, 'El costo del combustible sale de la carga de m³ (costo de compra)'),
 ('Compra tienda%',            'otro_margen', 11, 'Tienda y lubricantes: su margen ayuda a cubrir los fijos'),
 ('Ventas tienda%',            'otro_margen', 12, 'Tienda y lubricantes: su margen ayuda a cubrir los fijos'),
 ('Sueldos%',                  'fijo', 20, NULL),
 ('Servicios%',                'fijo', 21, NULL),
 ('Honorarios%',               'fijo', 22, NULL),
 ('Mantenimiento%',            'fijo', 23, NULL),
 ('Seguro%',                   'fijo', 24, NULL),
 ('Varios%',                   'fijo', 25, NULL),
 ('Flete%',                    'variable', 30, 'Se mueve con los m³ comprados'),
 ('Cami_n propio%',            'variable', 31, NULL),
 ('Gastos bancarios%',         'variable', 32, 'Comisiones de tarjetas y QR: se mueven con las ventas'),
 ('Impuestos%',                'variable', 33, 'IIBB e impuesto al cheque: se mueven con las ventas'),
 ('Proyecto%',                 'excluir', 40, 'Inversión: no es costo de operar'),
 ('Cambio de Imagen%',         'excluir', 41, 'Inversión: no es costo de operar'),
 ('Cheque%',                   'excluir', 42, NULL),
 ('%pr_stamo%',                'deuda', 50, 'Cuotas de préstamos: se suman en el punto de equilibrio "con deuda"'),
 ('Aportes%',                  'excluir', 60, 'Aportes y retiros de socios'),
 ('%socio%',                   'excluir', 61, NULL),
 ('Ventas%',                   'excluir', 70, NULL),
 ('Cobranza%',                 'excluir', 71, NULL),
 ('Otros ingresos%',           'excluir', 72, NULL)
ON CONFLICT (patron) DO NOTHING;

INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('productos_combustible', '["Nafta Súper","Nafta Premium","Gasoil","Gasoil Premium"]', 'Productos que se cargan en el volumen vendido (m³)'),
  ('umbrales_indicadores', '{"liquidez_corriente":[1,1.5],"prueba_acida":[0.7,1],"liquidez_inmediata":[0.2,0.5],"margen_seguridad":[0,0.2],"dias_caja":[3,7]}',
   'Semáforo de los indicadores: [rojo debajo de, verde desde]')
ON CONFLICT (clave) DO NOTHING;

-- ===================== cálculos por mes =====================
-- Liquidez de corto plazo de un mes (pesos corrientes de ese mes)
CREATE OR REPLACE FUNCTION ind_liquidez_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_saldo numeric; v_egr numeric; v_cargado boolean; v_caja_manual boolean; v_dias int;
  v_rub jsonb; ac numeric; pc numeric; disp numeric; cred numeric; inv numeric;
BEGIN
  v_dias := extract(day FROM (make_date(p_anio, p_mes, 1) + interval '1 month - 1 day'))::int;
  SELECT total INTO v_saldo FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1) AND concepto ILIKE 'SALDO FINAL%' ORDER BY orden LIMIT 1;
  SELECT abs(total) INTO v_egr FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1) AND concepto ILIKE 'TOTAL EGRESOS%' ORDER BY orden LIMIT 1;
  v_cargado := EXISTS (SELECT 1 FROM posicion_corto_plazo WHERE anio = p_anio AND mes = p_mes AND rubro NOT IN ('CAJA_BANCOS','CAJA_NEGATIVA'));
  v_caja_manual := EXISTS (SELECT 1 FROM posicion_corto_plazo WHERE anio = p_anio AND mes = p_mes AND rubro = 'CAJA_BANCOS');

  WITH b AS (
    SELECT r.codigo, r.nombre, r.lado, r.clase, r.orden, p.observacion,
      coalesce(p.importe, CASE
        WHEN r.codigo = 'CAJA_BANCOS' THEN greatest(v_saldo, 0)
        WHEN r.codigo = 'CAJA_NEGATIVA' AND NOT v_caja_manual THEN greatest(-v_saldo, 0) END) importe,
      p.importe IS NULL AND r.automatico auto
    FROM rubros_corto_plazo r
    LEFT JOIN posicion_corto_plazo p ON p.rubro = r.codigo AND p.anio = p_anio AND p.mes = p_mes
    WHERE r.activo)
  SELECT coalesce(jsonb_agg(jsonb_build_object('codigo', codigo, 'nombre', nombre, 'lado', lado, 'clase', clase,
           'importe', importe, 'automatico', auto, 'observacion', observacion) ORDER BY lado, orden) FILTER (WHERE importe > 0), '[]'),
         coalesce(sum(importe) FILTER (WHERE lado = 'activo'), 0),
         coalesce(sum(importe) FILTER (WHERE lado = 'pasivo'), 0),
         coalesce(sum(importe) FILTER (WHERE clase = 'disponible'), 0),
         coalesce(sum(importe) FILTER (WHERE clase = 'credito'), 0),
         coalesce(sum(importe) FILTER (WHERE clase = 'inventario'), 0)
    INTO v_rub, ac, pc, disp, cred, inv FROM b;

  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes, 'completo', v_cargado, 'hay_cash_flow', v_saldo IS NOT NULL,
    'rubros', v_rub, 'activo_corriente', ac, 'pasivo_corriente', pc, 'disponible', disp, 'creditos', cred, 'inventario', inv,
    -- los ratios sólo tienen sentido con la posición cargada (si no, el pasivo está incompleto)
    'liquidez_corriente', CASE WHEN v_cargado AND pc > 0 THEN round(ac / pc, 3) END,
    'prueba_acida',       CASE WHEN v_cargado AND pc > 0 THEN round((ac - inv) / pc, 3) END,
    'liquidez_inmediata', CASE WHEN v_cargado AND pc > 0 THEN round(disp / pc, 3) END,
    'capital_trabajo',    CASE WHEN v_cargado THEN ac - pc END,
    -- días de caja: con lo disponible, cuántos días de pagos del mes se cubren (no necesita carga manual)
    'egreso_diario', CASE WHEN v_egr > 0 THEN round(v_egr / v_dias, 2) END,
    'dias_caja', CASE WHEN v_egr > 0 AND v_saldo IS NOT NULL THEN round(greatest(v_saldo, 0) / (v_egr / v_dias), 1) END);
END $f$;

-- Punto de equilibrio en m³ de un mes (pesos corrientes de ese mes)
CREATE OR REPLACE FUNCTION ind_equilibrio_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_dias int; m3 numeric; venta numeric; compra numeric; v_prod jsonb; v_lineas jsonb; v_sin jsonb;
  cf numeric; var numeric; deuda numeric; otro numeric; mc_m3 numeric; cf_neto numeric; pe numeric; pe_d numeric; v_hay_cf boolean;
BEGIN
  v_dias := extract(day FROM (make_date(p_anio, p_mes, 1) + interval '1 month - 1 day'))::int;
  SELECT sum(v.m3), sum(v.venta), sum(v.costo_compra),
         jsonb_agg(jsonb_build_object('producto', v.producto, 'm3', v.m3, 'venta', v.venta, 'costo_compra', v.costo_compra,
           'margen_m3', round((v.venta - v.costo_compra) / v.m3, 2)) ORDER BY v.m3 DESC)
    INTO m3, venta, compra, v_prod FROM ventas_volumen v WHERE v.anio = p_anio AND v.mes = p_mes;

  v_hay_cf := EXISTS (SELECT 1 FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1));
  WITH l AS (
    SELECT c.concepto, c.total, c.orden,
      coalesce((SELECT p.comportamiento FROM pe_lineas p WHERE c.concepto ILIKE p.patron ORDER BY p.orden, p.patron LIMIT 1),
               CASE WHEN c.total < 0 THEN 'sin_clasificar' ELSE 'excluir' END) comp
    FROM cashflow_semanal c WHERE c.periodo = make_date(p_anio, p_mes, 1) AND coalesce(c.total, 0) <> 0)
  SELECT coalesce(jsonb_agg(jsonb_build_object('linea', concepto, 'comportamiento', comp,
           'importe', CASE WHEN comp = 'otro_margen' THEN total ELSE -total END) ORDER BY orden)   -- costos en positivo; tienda con su signo
           FILTER (WHERE comp IN ('fijo','variable','deuda') AND total < 0 OR comp = 'otro_margen'), '[]'),
         coalesce(jsonb_agg(jsonb_build_object('linea', concepto, 'importe', -total) ORDER BY orden) FILTER (WHERE comp = 'sin_clasificar'), '[]'),
         coalesce(sum(-total) FILTER (WHERE comp = 'fijo' AND total < 0), 0),
         coalesce(sum(-total) FILTER (WHERE comp = 'variable' AND total < 0), 0),
         coalesce(sum(-total) FILTER (WHERE comp = 'deuda' AND total < 0), 0),
         coalesce(sum(total) FILTER (WHERE comp = 'otro_margen'), 0)
    INTO v_lineas, v_sin, cf, var, deuda, otro FROM l;

  cf_neto := greatest(cf - greatest(otro, 0), 0);   -- el margen de la tienda ayuda a cubrir fijos (si es negativo no se suma)
  IF m3 > 0 THEN
    mc_m3 := (venta - compra - var) / m3;            -- margen de contribución por m³
    IF mc_m3 > 0 THEN pe := cf_neto / mc_m3; pe_d := (cf_neto + deuda) / mc_m3; END IF;
  END IF;

  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes, 'dias', v_dias,
    'completo', m3 > 0 AND v_hay_cf, 'hay_volumen', coalesce(m3, 0) > 0, 'hay_cash_flow', v_hay_cf,
    'productos', coalesce(v_prod, '[]'), 'lineas', v_lineas, 'sin_clasificar', v_sin,
    'm3', m3, 'venta', venta, 'costo_compra', compra,
    'precio_m3', round(venta / nullif(m3, 0), 2), 'costo_m3', round(compra / nullif(m3, 0), 2),
    'margen_bruto_m3', round((venta - compra) / nullif(m3, 0), 2),
    'variables_otros', var, 'variables_otros_m3', round(var / nullif(m3, 0), 2),
    'margen_contribucion_m3', round(mc_m3, 2),
    'margen_contribucion_pct', round((venta - compra - var) / nullif(venta, 0), 4),
    'costos_fijos', cf, 'otro_margen', otro, 'costos_fijos_netos', cf_neto, 'servicio_deuda', deuda,
    'pe_m3', round(pe, 1), 'pe_m3_con_deuda', round(pe_d, 1),
    'pe_pesos', round(pe * venta / nullif(m3, 0), 0), 'pe_pesos_con_deuda', round(pe_d * venta / nullif(m3, 0), 0),
    'pe_m3_dia', round(pe / v_dias, 2), 'pe_m3_dia_con_deuda', round(pe_d / v_dias, 2), 'm3_dia', round(m3 / v_dias, 2),
    'margen_seguridad', CASE WHEN m3 > 0 AND pe IS NOT NULL THEN round(1 - pe / m3, 4) END,
    'margen_seguridad_con_deuda', CASE WHEN m3 > 0 AND pe_d IS NOT NULL THEN round(1 - pe_d / m3, 4) END,
    'resultado_operativo_estimado', CASE WHEN mc_m3 IS NOT NULL THEN round(m3 * mc_m3 - cf_neto, 0) END);
END $f$;

-- ===================== todo junto para el tablero y la IA =====================
-- (reemplazada en 07_ciclo_caja.sql, que le agrega el bloque "ciclo")
CREATE OR REPLACE FUNCTION api_indicadores(p_anio int DEFAULT 2026, p_mes int DEFAULT 9) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE b_anio int; b_mes int; b_idx numeric; v_meses jsonb := '[]'; m int; liq jsonb; pe jsonb; fac numeric;
  ing numeric; egr numeric; v_ipc jsonb := '[]'; v_falt jsonb := '[]'; v_liq jsonb := '[]'; v_pe jsonb := '[]';
  MESES text[] := ARRAY['enero','febrero','marzo','abril','mayo','junio','julio','agosto','septiembre','octubre','noviembre','diciembre'];
  liq_act jsonb; pe_act jsonb; i_ant numeric; i_dic numeric; i_mes numeric;
BEGIN
  -- base del ajuste: pesos del mes analizado (o del último IPC publicado antes)
  SELECT anio, mes, indice INTO b_anio, b_mes, b_idx FROM ipc_mensual
   WHERE (anio, mes) <= (p_anio, p_mes) ORDER BY anio DESC, mes DESC LIMIT 1;
  SELECT indice INTO i_dic FROM ipc_mensual WHERE anio = p_anio - 1 AND mes = 12;

  FOR m IN 1..12 LOOP
    fac := CASE WHEN b_anio IS NOT NULL THEN ind_factor(p_anio, m, b_anio, b_mes) END;
    SELECT indice INTO i_mes FROM ipc_mensual WHERE anio = p_anio AND mes = m;
    SELECT indice INTO i_ant FROM ipc_mensual WHERE (anio, mes) = (CASE WHEN m = 1 THEN p_anio - 1 ELSE p_anio END, CASE WHEN m = 1 THEN 12 ELSE m - 1 END);
    v_ipc := v_ipc || jsonb_build_object('mes', m, 'indice', i_mes, 'variacion', round(i_mes / i_ant - 1, 4),
      'acumulada', round(i_mes / i_dic - 1, 4), 'factor', round(fac, 6));

    SELECT importe INTO ing FROM presupuesto WHERE anio = p_anio AND mes = m AND tipo = 'INGRESOS';
    SELECT importe INTO egr FROM presupuesto WHERE anio = p_anio AND mes = m AND tipo = 'EGRESOS';
    v_meses := v_meses || jsonb_build_object('mes', m, 'real', m <= p_mes, 'ingresos', ing, 'egresos', egr, 'resultado', ing - egr,
      'factor', round(fac, 6), 'ingresos_const', round(ing * fac, 0), 'egresos_const', round(egr * fac, 0), 'resultado_const', round((ing - egr) * fac, 0));

    IF m <= p_mes THEN
      liq := ind_liquidez_mes(p_anio, m);
      pe := ind_equilibrio_mes(p_anio, m);
      IF m = p_mes THEN liq_act := liq; pe_act := pe; END IF;
      v_liq := v_liq || jsonb_build_object('mes', m, 'completo', liq->'completo', 'activo_corriente', liq->'activo_corriente',
        'pasivo_corriente', liq->'pasivo_corriente', 'liquidez_corriente', liq->'liquidez_corriente', 'prueba_acida', liq->'prueba_acida',
        'liquidez_inmediata', liq->'liquidez_inmediata', 'capital_trabajo', liq->'capital_trabajo',
        'capital_trabajo_const', round((liq->>'capital_trabajo')::numeric * fac, 0), 'dias_caja', liq->'dias_caja');
      v_pe := v_pe || jsonb_build_object('mes', m, 'completo', pe->'completo', 'm3', pe->'m3', 'pe_m3', pe->'pe_m3',
        'pe_m3_con_deuda', pe->'pe_m3_con_deuda', 'margen_seguridad', pe->'margen_seguridad',
        'margen_contribucion_m3', pe->'margen_contribucion_m3',
        'margen_contribucion_m3_const', round((pe->>'margen_contribucion_m3')::numeric * fac, 2),
        'costos_fijos_netos', pe->'costos_fijos_netos', 'costos_fijos_netos_const', round((pe->>'costos_fijos_netos')::numeric * fac, 0));
    END IF;
  END LOOP;

  -- qué falta cargar para que los indicadores del mes estén completos
  IF NOT EXISTS (SELECT 1 FROM ipc_mensual WHERE anio = p_anio AND mes = p_mes) THEN
    v_falt := v_falt || jsonb_build_object('tipo', 'ipc', 'texto', 'IPC de ' || MESES[p_mes] || ' ' || p_anio || ' (INDEC)'); END IF;
  IF NOT EXISTS (SELECT 1 FROM ipc_mensual WHERE anio = p_anio AND mes < p_mes) THEN
    v_falt := v_falt || jsonb_build_object('tipo', 'ipc', 'texto', 'IPC de los meses anteriores de ' || p_anio || ' (para pasar todo a pesos constantes)'); END IF;
  IF NOT coalesce((liq_act->>'completo')::boolean, false) THEN
    v_falt := v_falt || jsonb_build_object('tipo', 'posicion', 'texto', 'Deudas y créditos al cierre de ' || MESES[p_mes] || ' (Refinor, SSR, préstamos, tarjetas a acreditar, stock)'); END IF;
  IF NOT coalesce((pe_act->>'hay_volumen')::boolean, false) THEN
    v_falt := v_falt || jsonb_build_object('tipo', 'volumen', 'texto', 'm³ vendidos de ' || MESES[p_mes] || ' por producto, con su venta y costo de compra'); END IF;
  IF jsonb_array_length(coalesce(pe_act->'sin_clasificar', '[]')) > 0 THEN
    v_falt := v_falt || jsonb_build_object('tipo', 'pe_linea', 'texto', 'Líneas del cash flow sin clasificar como fijo o variable: ' ||
      (SELECT string_agg(x->>'linea', ', ') FROM jsonb_array_elements(pe_act->'sin_clasificar') x)); END IF;

  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes,
    'umbrales', param('umbrales_indicadores'),
    'ipc', jsonb_build_object('base', CASE WHEN b_anio IS NOT NULL THEN jsonb_build_object('anio', b_anio, 'mes', b_mes, 'indice', b_idx,
              'texto', 'pesos de ' || MESES[b_mes] || ' ' || b_anio) END, 'meses', v_ipc),
    'evolucion', v_meses,
    'liquidez', jsonb_build_object('actual', liq_act, 'meses', v_liq),
    'equilibrio', jsonb_build_object('actual', pe_act, 'meses', v_pe),
    'faltantes', v_falt);
END $f$;

-- ===================== carga (auditor) =====================
CREATE OR REPLACE FUNCTION ind_carga_inicio(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_anio int; v_mes int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_anio := (p->>'anio')::int; v_mes := (p->>'mes')::int; EXCEPTION WHEN others THEN v_anio := NULL; END;
  IF v_anio IS NULL OR v_mes NOT BETWEEN 1 AND 12 THEN
    v_anio := extract(year FROM hoy_ar())::int; v_mes := extract(month FROM hoy_ar())::int; END IF;
  RETURN jsonb_build_object('ok', true, 'anio', v_anio, 'mes', v_mes,
    'rubros', (SELECT coalesce(jsonb_agg(jsonb_build_object('codigo', r.codigo, 'nombre', r.nombre, 'lado', r.lado, 'clase', r.clase,
        'ayuda', r.ayuda, 'automatico', r.automatico, 'importe', p.importe, 'observacion', p.observacion) ORDER BY r.lado, r.orden), '[]')
      FROM rubros_corto_plazo r LEFT JOIN posicion_corto_plazo p ON p.rubro = r.codigo AND p.anio = v_anio AND p.mes = v_mes WHERE r.activo),
    'volumen', (SELECT coalesce(jsonb_agg(to_jsonb(v) - 'cargado_por' - 'actualizado_en' ORDER BY v.producto), '[]')
      FROM ventas_volumen v WHERE v.anio = v_anio AND v.mes = v_mes),
    'productos', param('productos_combustible'),
    'ipc', (SELECT coalesce(jsonb_agg(jsonb_build_object('anio', anio, 'mes', mes, 'indice', indice, 'fuente', fuente) ORDER BY anio DESC, mes DESC), '[]')
      FROM (SELECT * FROM ipc_mensual ORDER BY anio DESC, mes DESC LIMIT 36) i),
    'pe_lineas', (SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.orden, l.patron), '[]') FROM pe_lineas l),
    'saldo_cash_flow', (SELECT total FROM cashflow_semanal WHERE periodo = make_date(v_anio, v_mes, 1) AND concepto ILIKE 'SALDO FINAL%' ORDER BY orden LIMIT 1));
END $f$;

CREATE OR REPLACE FUNCTION ind_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_uid int; v_tipo text := p->>'tipo'; v_anio int; v_mes int; x jsonb; v_imp numeric; v_n int := 0;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_uid := (yo->>'id')::int;
  BEGIN v_anio := (p->>'anio')::int; v_mes := (p->>'mes')::int;
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END;
  IF v_tipo <> 'pe_linea' AND (v_anio NOT BETWEEN 2015 AND 2100 OR v_mes NOT BETWEEN 1 AND 12 OR v_anio IS NULL OR v_mes IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END IF;

  BEGIN
    IF v_tipo = 'ipc' THEN
      IF nullif(p->>'indice', '') IS NULL THEN
        DELETE FROM ipc_mensual WHERE anio = v_anio AND mes = v_mes;
      ELSE
        v_imp := (p->>'indice')::numeric;
        IF v_imp <= 0 THEN RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'El índice tiene que ser mayor a cero'; END IF;
        INSERT INTO ipc_mensual(anio, mes, indice, fuente, cargado_por) VALUES (v_anio, v_mes, v_imp,
          coalesce(nullif(trim(left(p->>'fuente', 80)), ''), 'INDEC · IPC nivel general'), v_uid)
        ON CONFLICT (anio, mes) DO UPDATE SET indice = EXCLUDED.indice, fuente = EXCLUDED.fuente, cargado_por = v_uid, actualizado_en = now();
      END IF;
      v_n := 1;

    ELSIF v_tipo = 'posicion' THEN
      FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'filas', '[]')) LOOP
        IF NOT EXISTS (SELECT 1 FROM rubros_corto_plazo WHERE codigo = x->>'rubro') THEN
          RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'Rubro desconocido: ' || coalesce(x->>'rubro', ''); END IF;
        IF nullif(x->>'importe', '') IS NULL THEN
          DELETE FROM posicion_corto_plazo WHERE anio = v_anio AND mes = v_mes AND rubro = x->>'rubro';
        ELSE
          v_imp := round((x->>'importe')::numeric, 2);
          IF v_imp < 0 THEN RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'Los saldos se cargan en positivo'; END IF;
          INSERT INTO posicion_corto_plazo(anio, mes, rubro, importe, observacion, cargado_por)
          VALUES (v_anio, v_mes, x->>'rubro', v_imp, nullif(trim(left(x->>'observacion', 200)), ''), v_uid)
          ON CONFLICT (anio, mes, rubro) DO UPDATE SET importe = EXCLUDED.importe, observacion = EXCLUDED.observacion,
            cargado_por = v_uid, actualizado_en = now();
        END IF;
        v_n := v_n + 1;
      END LOOP;

    ELSIF v_tipo = 'volumen' THEN
      FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'filas', '[]')) LOOP
        IF coalesce(trim(x->>'producto'), '') = '' OR length(x->>'producto') > 40 THEN
          RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'Falta el producto'; END IF;
        IF nullif(x->>'m3', '') IS NULL THEN
          DELETE FROM ventas_volumen WHERE anio = v_anio AND mes = v_mes AND producto = trim(x->>'producto');
        ELSE
          IF (x->>'m3')::numeric <= 0 OR coalesce(nullif(x->>'venta', '')::numeric, -1) < 0 OR coalesce(nullif(x->>'costo_compra', '')::numeric, -1) < 0 THEN
            RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = trim(x->>'producto') || ': cargá m³, venta y costo de compra'; END IF;
          INSERT INTO ventas_volumen(anio, mes, producto, m3, venta, costo_compra, cargado_por)
          VALUES (v_anio, v_mes, trim(x->>'producto'), (x->>'m3')::numeric, (x->>'venta')::numeric, (x->>'costo_compra')::numeric, v_uid)
          ON CONFLICT (anio, mes, producto) DO UPDATE SET m3 = EXCLUDED.m3, venta = EXCLUDED.venta, costo_compra = EXCLUDED.costo_compra,
            cargado_por = v_uid, actualizado_en = now();
        END IF;
        v_n := v_n + 1;
      END LOOP;

    ELSIF v_tipo = 'pe_linea' THEN
      IF coalesce(trim(p->>'patron'), '') = '' OR length(p->>'patron') > 80 THEN RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'Indicá la línea del cash flow'; END IF;
      IF p->>'comportamiento' = 'borrar' THEN DELETE FROM pe_lineas WHERE patron = p->>'patron';
      ELSE
        INSERT INTO pe_lineas(patron, comportamiento, orden, nota)
        VALUES (trim(p->>'patron'), p->>'comportamiento', coalesce(nullif(p->>'orden', '')::int, 45), nullif(trim(left(p->>'nota', 200)), ''))
        ON CONFLICT (patron) DO UPDATE SET comportamiento = EXCLUDED.comportamiento, orden = EXCLUDED.orden, nota = coalesce(EXCLUDED.nota, pe_lineas.nota);
      END IF;
      v_n := 1;
    ELSE
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'Tipo de carga inválido';
    END IF;
  EXCEPTION
    WHEN raise_exception THEN RETURN jsonb_build_object('ok', false, 'error', SQLERRM);   -- todo o nada: se deshace lo del bloque
    WHEN check_violation OR invalid_text_representation OR numeric_value_out_of_range THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Revisá los valores: alguno no es válido');
  END;

  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'indicadores_' || v_tipo,
    jsonb_build_object('anio', v_anio, 'mes', v_mes, 'filas', v_n));
  RETURN jsonb_build_object('ok', true, 'guardados', v_n);
END $f$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION ind_factor(int, int, int, int), ind_liquidez_mes(int, int), ind_equilibrio_mes(int, int),
  api_indicadores(int, int), ind_carga_inicio(text, jsonb), ind_guardar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION api_indicadores(int, int), ind_carga_inicio(text, jsonb), ind_guardar(text, jsonb) TO portal_api;

COMMIT;
