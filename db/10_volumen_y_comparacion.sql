-- CPN² · El Portal de Cafayate · volumen vendido desde el Power BI de MVM + comparación MVM vs CPN²
-- Migración aditiva. Se corre como portal_owner, después de 09_mvm_powerbi.sql.
--
-- 1) ventas_volumen (lo que usa nuestro punto de equilibrio) se completa con los datos de MVM, lote 3:
--    m³ = suma de mvm_ventas_m3 del mes; venta = ingresos de combustible de la playa (turnos, tarjetas, QR,
--    remito, efectivo extra y cuenta corriente); costo_compra = COMPRA COMBUSTIBLE. MVM no separa venta y costo
--    por producto, así que va una sola fila "Combustibles (total)" por mes. Lo que cargue un usuario tiene prioridad.
-- 2) Comparación: para cada mes, lo que calculaba MVM (mvm_resultados) al lado de lo que calculamos nosotros
--    con nuestras fórmulas (ind_equilibrio_mes y los mismos datos). No se fuerza que coincidan: se muestran las dos
--    cifras y la diferencia para revisarlas.

BEGIN;

CREATE OR REPLACE FUNCTION mvm_venta_combustible(p_anio int, p_mes int) RETURNS TABLE(venta numeric, costo numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT coalesce(sum(importe) FILTER (WHERE tipo = 'INGRESOS' AND unidad_negocio = 'PLAYA'
           AND imputacion IN ('VENTAS TURNO 1','VENTAS TURNO 2','VENTAS TURNO 3','TARJETAS','QR','REMITO','EXT EFECTIVO','CTA CTE')), 0),
         coalesce(sum(importe) FILTER (WHERE tipo = 'EGRESOS' AND imputacion = 'COMPRA COMBUSTIBLE'), 0)
  FROM mvm_movimientos
  WHERE fecha >= make_date(p_anio, p_mes, 1) AND fecha < make_date(p_anio, p_mes, 1) + interval '1 month'
$f$;

ALTER TABLE ventas_volumen ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
DELETE FROM ventas_volumen WHERE lote_id = 3 AND cargado_por IS NULL;
INSERT INTO ventas_volumen(anio, mes, producto, m3, venta, costo_compra, lote_id)
SELECT v.anio, v.mes, 'Combustibles (total)', v.m3, c.venta, c.costo, 3
FROM (SELECT anio, mes, sum(m3) m3 FROM mvm_ventas_m3 GROUP BY 1, 2 HAVING sum(m3) > 0) v
CROSS JOIN LATERAL mvm_venta_combustible(v.anio, v.mes) c
WHERE c.venta > 0
  AND NOT EXISTS (SELECT 1 FROM ventas_volumen x WHERE x.anio = v.anio AND x.mes = v.mes AND x.cargado_por IS NOT NULL)
ON CONFLICT (anio, mes, producto) DO NOTHING;

-- comparación de un mes: MVM (sus medidas) vs CPN² (nuestras fórmulas)
CREATE OR REPLACE FUNCTION comparacion_mvm_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE r record; pe jsonb; mep numeric; vc record; n_m3 numeric; fila jsonb := '[]';
BEGIN
  SELECT * INTO r FROM mvm_resultados_mes WHERE anio = p_anio AND mes = p_mes;
  SELECT cotizacion INTO mep FROM dolar_mep WHERE anio = p_anio AND mes = p_mes;
  SELECT * INTO vc FROM mvm_venta_combustible(p_anio, p_mes);
  SELECT sum(m3) INTO n_m3 FROM ventas_volumen WHERE anio = p_anio AND mes = p_mes;
  pe := ind_equilibrio_mes(p_anio, p_mes);

  -- [indicador, unidad, MVM, CPN², nota]
  fila := jsonb_build_array(
    jsonb_build_array('m³ vendidos', 'm3', r.m3, n_m3, 'Mismo dato (sale del Power BI hasta oct-2026)'),
    jsonb_build_array('Precio de venta por m³', 'ARS/m3',
      (SELECT valor FROM mvm_resultados WHERE anio = p_anio AND mes = p_mes AND indicador = 'pv'),
      pe->'precio_m3', 'CPN²: venta de combustible / m³'),
    jsonb_build_array('Costo variable por m³', 'ARS/m3',
      (SELECT valor FROM mvm_resultados WHERE anio = p_anio AND mes = p_mes AND indicador = 'cv'),
      CASE WHEN n_m3 > 0 THEN round((vc.costo + coalesce((pe->>'variables_otros')::numeric, 0)) / n_m3, 2) END,
      'MVM: todos los costos variables / m³ · CPN²: compra de combustible + variables del cash flow'),
    jsonb_build_array('Margen bruto', '%', round((SELECT valor FROM mvm_resultados WHERE anio = p_anio AND mes = p_mes AND indicador = 'margen_bruto') * 100, 2),
      round(((pe->>'margen_contribucion_pct')::numeric) * 100, 2), 'MVM: (ingresos - variables) / ingresos · CPN²: margen de contribución del combustible'),
    jsonb_build_array('Costos fijos del mes', 'ARS',
      (SELECT valor FROM mvm_resultados WHERE anio = p_anio AND mes = p_mes AND indicador = 'costos_fijos'),
      pe->'costos_fijos', 'CPN²: líneas fijas del cash flow semanal (sólo meses con cash flow cargado)'),
    jsonb_build_array('Punto de equilibrio', 'm3', r.punto_equilibrio_m3, pe->'pe_m3',
      'MVM: su medida punto_equilibrio_m3 · CPN²: fijos netos / margen de contribución por m³'),
    jsonb_build_array('Punto de equilibrio con cuotas de préstamos', 'm3', NULL, pe->'pe_m3_con_deuda', 'MVM no lo calcula'),
    jsonb_build_array('Beneficio antes de impuestos', 'USD', round(r.beneficio_antes_imp_usd, 0),
      CASE WHEN mep > 0 AND pe->>'resultado_operativo_estimado' IS NOT NULL THEN round((pe->>'resultado_operativo_estimado')::numeric / mep, 0) END,
      'CPN²: resultado operativo estimado del punto de equilibrio, pasado a USD con el MEP del mes'),
    jsonb_build_array('Beneficio después de impuestos', 'USD', round(r.beneficio_neto_usd, 0), NULL, 'Falta definir nuestra fórmula'),
    jsonb_build_array('Rentabilidad después de impuestos', '%', round(r.rentabilidad_neta * 100, 2), NULL, 'Falta definir nuestra fórmula')
  );
  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes, 'mep', mep,
    'hay_mvm', r.anio IS NOT NULL, 'cpn2_completo', (pe->>'completo')::boolean,
    'faltan_cpn2', CASE WHEN NOT coalesce((pe->>'hay_cash_flow')::boolean, false) THEN 'Falta el cash flow semanal del mes para calcular nuestros costos fijos' END,
    'filas', (SELECT jsonb_agg(jsonb_build_object('indicador', x->>0, 'unidad', x->>1, 'mvm', x->2, 'cpn2', x->3, 'nota', x->>4,
                'diferencia', CASE WHEN jsonb_typeof(x->2) = 'number' AND jsonb_typeof(x->3) = 'number' THEN round((x->>3)::numeric - (x->>2)::numeric, 2) END,
                'diferencia_pct', CASE WHEN jsonb_typeof(x->2) = 'number' AND jsonb_typeof(x->3) = 'number' AND (x->>2)::numeric <> 0
                                   THEN round(((x->>3)::numeric / (x->>2)::numeric - 1) * 100, 1) END))
              FROM jsonb_array_elements(fila) x));
END $f$;

-- ?anio&mes: un mes con el detalle; sin mes: todos los meses del año con MVM y/o CPN²
CREATE OR REPLACE FUNCTION mvm_comparar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_anio int; v_mes int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_reportes')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_anio := coalesce(nullif(p->>'anio', '')::int, 2026); v_mes := nullif(p->>'mes', '')::int;
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END;
  RETURN jsonb_build_object('ok', true, 'anio', v_anio,
    'meses', (SELECT coalesce(jsonb_agg(comparacion_mvm_mes(v_anio, m) ORDER BY m), '[]') FROM generate_series(1, 12) m
              WHERE (v_mes IS NULL OR m = v_mes)
                AND (EXISTS (SELECT 1 FROM mvm_resultados WHERE anio = v_anio AND mes = m)
                  OR EXISTS (SELECT 1 FROM cashflow_semanal WHERE periodo = make_date(v_anio, m, 1)))));
END $f$;

REVOKE EXECUTE ON FUNCTION mvm_venta_combustible(int, int), comparacion_mvm_mes(int, int), mvm_comparar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mvm_comparar(text, jsonb) TO portal_api;

COMMIT;
