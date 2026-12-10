-- 07 · Ciclo de caja y cobertura de cuotas (indicadores de prioridad alta)
-- Se calculan con lo que ya se carga: deudas y créditos al cierre (posicion_corto_plazo), m³ con su costo
-- (ventas_volumen) y el cash flow. No agregan tablas.
--   Días de pago a proveedores de combustible = deuda Refinor + SSR / costo diario del combustible
--   Días de cobro (tarjetas, QR y remitos)    = tarjetas y remitos a cobrar / cobranzas diferidas diarias
--   Días de stock de combustible               = stock en tanques / costo diario del combustible
--   Ciclo de caja                              = días de stock + días de cobro − días de pago
--   Cobertura de cuotas                        = resultado operativo del cash flow / cuotas de préstamos pagadas
-- El costo diario sale de los m³ cargados (costo de compra); si no están, de lo pagado en "Compra combustible".
-- Reemplaza api_indicadores de 06 (agrega "ciclo"). Se puede volver a correr.
BEGIN;

INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('lineas_cobro_diferido', '["Cobranzas PAYWAY%","Cobranza QR%","Cobranza MERCADO PAGO%","Cobranza Ventas con Remito%"]',
   'Líneas del cash flow que se cobran con demora (tarjetas, QR, remitos): base de los días de cobro'),
  ('lineas_inversion', '["Proyecto%","Cambio de Imagen%"]',
   'Líneas del cash flow que son inversión y no gasto de operar: se muestran aparte en la cobertura de cuotas')
ON CONFLICT (clave) DO NOTHING;

UPDATE parametros_carga SET valor = '{"cobertura_cuotas":[1,1.25]}'::jsonb || valor
 WHERE clave = 'umbrales_indicadores' AND NOT valor ? 'cobertura_cuotas';

CREATE OR REPLACE FUNCTION ind_ciclo_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_per date := make_date(p_anio, p_mes, 1); v_dias int; v_pos boolean; v_hay_cf boolean;
  deuda_comb numeric; a_cobrar numeric; stock numeric; costo numeric; base_costo text; cobros numeric;
  res_op numeric; inversiones numeric; cuotas numeric; d_pago numeric; d_cobro numeric; d_stock numeric;
BEGIN
  v_dias := extract(day FROM (v_per + interval '1 month - 1 day'))::int;
  v_hay_cf := EXISTS (SELECT 1 FROM cashflow_semanal WHERE periodo = v_per);
  v_pos := EXISTS (SELECT 1 FROM posicion_corto_plazo WHERE anio = p_anio AND mes = p_mes AND rubro NOT IN ('CAJA_BANCOS','CAJA_NEGATIVA'));
  SELECT coalesce(sum(importe) FILTER (WHERE rubro IN ('DEUDA_REFINOR','DEUDA_SSR')), 0),
         coalesce(sum(importe) FILTER (WHERE rubro IN ('PAYWAY_A_COBRAR','REMITOS_A_COBRAR')), 0),
         coalesce(sum(importe) FILTER (WHERE rubro = 'STOCK_COMBUSTIBLE'), 0)
    INTO deuda_comb, a_cobrar, stock FROM posicion_corto_plazo WHERE anio = p_anio AND mes = p_mes;

  -- costo diario del combustible: lo devengado (m³ cargados) o, si falta, lo pagado en el mes
  SELECT sum(costo_compra) INTO costo FROM ventas_volumen WHERE anio = p_anio AND mes = p_mes;
  IF coalesce(costo, 0) > 0 THEN base_costo := 'volumen';
  ELSE
    SELECT sum(-total) INTO costo FROM cashflow_semanal WHERE periodo = v_per AND concepto ILIKE 'Compra combustible%' AND total < 0;
    base_costo := CASE WHEN costo > 0 THEN 'cash_flow' END;
  END IF;

  SELECT sum(c.total) INTO cobros FROM cashflow_semanal c
   WHERE c.periodo = v_per AND c.total > 0
     AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(param('lineas_cobro_diferido'), '[]')) p WHERE c.concepto ILIKE p);
  SELECT total INTO res_op FROM cashflow_semanal WHERE periodo = v_per AND concepto ILIKE 'RESULTADO OPERATIVO%' ORDER BY orden LIMIT 1;
  SELECT coalesce(sum(-c.total), 0) INTO inversiones FROM cashflow_semanal c
   WHERE c.periodo = v_per AND c.total < 0
     AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(param('lineas_inversion'), '[]')) p WHERE c.concepto ILIKE p);
  SELECT coalesce(sum(-c.total), 0) INTO cuotas FROM cashflow_semanal c
   WHERE c.periodo = v_per AND c.total < 0
     AND (SELECT p.comportamiento FROM pe_lineas p WHERE c.concepto ILIKE p.patron ORDER BY p.orden, p.patron LIMIT 1) = 'deuda';

  IF v_pos AND costo > 0 THEN d_pago := round(deuda_comb / (costo / v_dias), 1); d_stock := round(stock / (costo / v_dias), 1); END IF;
  IF v_pos AND cobros > 0 THEN d_cobro := round(a_cobrar / (cobros / v_dias), 1); END IF;

  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes, 'dias', v_dias, 'hay_posicion', v_pos, 'hay_cash_flow', v_hay_cf,
    'base_costo', base_costo, 'costo_combustible', costo, 'costo_diario', round(costo / v_dias, 2),
    'cobros_diferidos', cobros, 'cobro_diario', round(cobros / v_dias, 2),
    'deuda_combustible', CASE WHEN v_pos THEN deuda_comb END, 'a_cobrar', CASE WHEN v_pos THEN a_cobrar END,
    'stock_combustible', CASE WHEN v_pos THEN stock END,
    'dias_pago', d_pago, 'dias_cobro', d_cobro, 'dias_stock', d_stock,
    'ciclo_caja', CASE WHEN d_pago IS NOT NULL AND d_cobro IS NOT NULL AND d_stock IS NOT NULL THEN d_stock + d_cobro - d_pago END,
    'resultado_operativo', res_op, 'inversiones', inversiones, 'cuotas', cuotas,
    'cobertura_cuotas', CASE WHEN cuotas > 0 AND res_op IS NOT NULL THEN round(res_op / cuotas, 2) END,
    'cobertura_sin_inversiones', CASE WHEN cuotas > 0 AND res_op IS NOT NULL THEN round((res_op + inversiones) / cuotas, 2) END);
END $f$;

-- api_indicadores: igual que en 06, más el bloque "ciclo"
CREATE OR REPLACE FUNCTION api_indicadores(p_anio int DEFAULT 2026, p_mes int DEFAULT 9) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE b_anio int; b_mes int; b_idx numeric; v_meses jsonb := '[]'; m int; liq jsonb; pe jsonb; fac numeric;
  ing numeric; egr numeric; v_ipc jsonb := '[]'; v_falt jsonb := '[]'; v_liq jsonb := '[]'; v_pe jsonb := '[]';
  MESES text[] := ARRAY['enero','febrero','marzo','abril','mayo','junio','julio','agosto','septiembre','octubre','noviembre','diciembre'];
  liq_act jsonb; pe_act jsonb; ci jsonb; ci_act jsonb; v_ci jsonb := '[]'; i_ant numeric; i_dic numeric; i_mes numeric;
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
      ci := ind_ciclo_mes(p_anio, m);
      IF m = p_mes THEN liq_act := liq; pe_act := pe; ci_act := ci; END IF;
      v_ci := v_ci || jsonb_build_object('mes', m, 'dias_pago', ci->'dias_pago', 'dias_cobro', ci->'dias_cobro', 'dias_stock', ci->'dias_stock',
        'ciclo_caja', ci->'ciclo_caja', 'cobertura_cuotas', ci->'cobertura_cuotas', 'cobertura_sin_inversiones', ci->'cobertura_sin_inversiones');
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
    'ciclo', jsonb_build_object('actual', ci_act, 'meses', v_ci),
    'faltantes', v_falt);
END $f$;

REVOKE EXECUTE ON FUNCTION ind_ciclo_mes(int, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION api_indicadores(int, int) TO portal_api;

COMMIT;
