-- CPN² · El Portal de Cafayate · rentabilidad después de impuestos y tendencia entre años
-- Migración aditiva. Se corre como portal_owner, después de 11_fuentes_importadas.sql. Se puede volver a correr.
--
-- Base: la base consolidada de movimientos (mvm_movimientos, ene-2024 en adelante), que es la única con historia
-- de varios años. Cada imputación se clasifica con nuestro criterio (tabla clasif_imputaciones, la ajusta el auditor):
--   venta      ingresos de la operación (turnos, tarjetas, QR, remitos, tienda, lubricantes)
--   costo      egresos de operar (combustible, sueldos, servicios, comisiones, flete, camión propio...)
--   impuesto   AFIP, IVA, IIBB, Rentas, impuesto al cheque, retenciones de Payway / Mercado Pago
--   inversion  proyecto de inversión, cambio de imagen, cámaras: no es gasto de operar, va aparte
--   financiero préstamos recibidos, cuotas, aportes y devoluciones a socios: NO son ingresos ni costos
--   excluir    movimientos internos (depósitos entre cuentas, "NO USAR", ajustes)
--   revisar    excluido pero se avisa (imputación "VER")
-- Diferencia con MVM: MVM suma los préstamos no bancarios como ingreso y las cuotas y devoluciones a socios como
-- costo fijo; acá van a "financiero" y no tocan la rentabilidad.
--
--   Resultado antes de impuestos    = ventas − costos
--   Resultado después de impuestos  = ventas − costos − impuestos
--   Resultado después de inversiones = resultado después de impuestos − inversiones
--   Rentabilidad = resultado / ventas
-- Es sobre lo cobrado y pagado en el mes (percibido), igual que el tablero de MVM.
--
-- Tendencia entre años: el año analizado y los dos anteriores, mes a mes y acumulado al mismo mes
-- (ene..mes de cada año). Las rentabilidades (%) y los m³ se comparan directo; los importes en pesos constantes
-- (IPC) sólo donde hay IPC cargado; si falta, va en "faltantes".

BEGIN;

CREATE TABLE IF NOT EXISTS clasif_imputaciones (
  patron text NOT NULL,                  -- ILIKE sobre la imputación
  tipo text NOT NULL DEFAULT '*' CHECK (tipo IN ('*','INGRESOS','EGRESOS')),
  clase text NOT NULL CHECK (clase IN ('venta','costo','impuesto','inversion','financiero','excluir','revisar')),
  orden int NOT NULL DEFAULT 100,
  nota text,
  cargado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (patron, tipo)
);

INSERT INTO clasif_imputaciones(patron, tipo, clase, orden, nota) VALUES
  ('DEPOSITO',                 '*', 'excluir', 10, 'Movimiento entre cuentas'),
  ('DEPÓSITO',                 '*', 'excluir', 10, 'Movimiento entre cuentas'),
  ('NO USA%',                  '*', 'excluir', 10, 'Marcado como no usar en la base'),
  ('AJUSTE',                   '*', 'excluir', 10, NULL),
  ('VER',                      '*', 'revisar', 10, 'Imputación pendiente de revisar'),
  ('PRÉSTAMO%',                '*', 'financiero', 20, 'Préstamos recibidos: financiación, no venta'),
  ('PRESTAMO%',                '*', 'financiero', 20, NULL),
  ('APORTE%SOCIO%',            '*', 'financiero', 20, NULL),
  ('CUOTA PRÉSTAMO%',          '*', 'financiero', 20, 'Devolución de deuda'),
  ('CUOTA PRESTAMO%',          '*', 'financiero', 20, NULL),
  ('DEVOLUCI%SOCIO%',          '*', 'financiero', 20, 'Devolución a socios'),
  ('PROYECTO%',                'EGRESOS', 'inversion', 30, NULL),
  ('CAMBIO DE IMAGEN%',        'EGRESOS', 'inversion', 30, NULL),
  ('CHEQUE PARA C%MARA',       'EGRESOS', 'inversion', 30, 'Cámaras de seguridad'),
  ('AFIP',                     'EGRESOS', 'impuesto', 40, NULL),
  ('IMP AFIP',                 'EGRESOS', 'impuesto', 40, NULL),
  ('IVA',                      'EGRESOS', 'impuesto', 40, NULL),
  ('IIBB%',                    'EGRESOS', 'impuesto', 40, NULL),
  ('RENTAS%',                  'EGRESOS', 'impuesto', 40, NULL),
  ('IMP. LEY 25413',           'EGRESOS', 'impuesto', 40, 'Impuesto al cheque'),
  ('IMPUESTOS EN %',           'EGRESOS', 'impuesto', 40, 'Retenciones de Payway / Mercado Pago'),
  ('VENTA%',                   'INGRESOS', 'venta', 50, NULL),
  ('TARJETAS',                 'INGRESOS', 'venta', 50, NULL),
  ('QR',                       'INGRESOS', 'venta', 50, NULL),
  ('REMITO',                   'INGRESOS', 'venta', 50, NULL),
  ('EXT EFECTIVO',             'INGRESOS', 'venta', 50, NULL),
  ('CTA CTE',                  'INGRESOS', 'venta', 50, NULL),
  ('OTROS INGRESOS',           'INGRESOS', 'venta', 50, NULL),
  ('VARIOS',                   'INGRESOS', 'venta', 50, NULL)
ON CONFLICT (patron, tipo) DO NOTHING;
-- lo que no coincide con ningún patrón: un egreso es costo; un ingreso queda sin clasificar (no suma a ventas y se avisa)

CREATE OR REPLACE FUNCTION clase_imputacion(p_tipo text, p_imp text) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT coalesce(
    (SELECT c.clase FROM clasif_imputaciones c
      WHERE (c.tipo = '*' OR c.tipo = p_tipo) AND trim(coalesce(p_imp, '')) ILIKE c.patron
      ORDER BY c.orden, length(c.patron) DESC LIMIT 1),
    CASE WHEN p_tipo = 'EGRESOS' THEN 'costo' ELSE 'sin_clasificar' END)
$f$;

-- m³ del mes: lo cargado en ventas_volumen o, si no hay, lo del Power BI
CREATE OR REPLACE FUNCTION m3_mes(p_anio int, p_mes int) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT coalesce((SELECT sum(m3) FROM ventas_volumen WHERE anio = p_anio AND mes = p_mes),
                  (SELECT sum(m3) FROM mvm_ventas_m3 WHERE anio = p_anio AND mes = p_mes))
$f$;

-- Resultado y rentabilidad de un mes (pesos corrientes del mes)
CREATE OR REPLACE FUNCTION ind_resultado_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_ini date := make_date(p_anio, p_mes, 1); vt numeric; co numeric; im numeric; inv numeric; fin numeric;
  sc numeric; rv numeric; v_imp jsonb; v_sc jsonb; v_hay boolean; rai numeric; rdi numeric; rdv numeric; m3 numeric;
BEGIN
  WITH m AS (
    SELECT clase_imputacion(tipo, imputacion) clase, trim(imputacion) imp, tipo,
           CASE WHEN tipo = 'INGRESOS' THEN importe ELSE -importe END imp_signo
    FROM mvm_movimientos WHERE fecha >= v_ini AND fecha < v_ini + interval '1 month')
  SELECT count(*) > 0,
         coalesce(sum(imp_signo) FILTER (WHERE clase = 'venta'), 0),
         coalesce(sum(-imp_signo) FILTER (WHERE clase = 'costo'), 0),
         coalesce(sum(-imp_signo) FILTER (WHERE clase = 'impuesto'), 0),
         coalesce(sum(-imp_signo) FILTER (WHERE clase = 'inversion'), 0),
         coalesce(sum(imp_signo) FILTER (WHERE clase = 'financiero'), 0),
         coalesce(sum(imp_signo) FILTER (WHERE clase = 'sin_clasificar'), 0),
         coalesce(sum(abs(imp_signo)) FILTER (WHERE clase = 'revisar'), 0)
    INTO v_hay, vt, co, im, inv, fin, sc, rv FROM m;

  SELECT coalesce(jsonb_agg(jsonb_build_object('imputacion', imp, 'importe', t) ORDER BY t DESC), '[]') INTO v_imp FROM (
    SELECT trim(imputacion) imp, sum(importe) t FROM mvm_movimientos
     WHERE fecha >= v_ini AND fecha < v_ini + interval '1 month' AND tipo = 'EGRESOS'
       AND clase_imputacion(tipo, imputacion) = 'impuesto' GROUP BY 1) x;
  SELECT coalesce(jsonb_agg(jsonb_build_object('tipo', tipo, 'imputacion', imp, 'importe', t, 'clase', cl) ORDER BY t DESC), '[]') INTO v_sc FROM (
    SELECT tipo, trim(imputacion) imp, clase_imputacion(tipo, imputacion) cl, sum(importe) t FROM mvm_movimientos
     WHERE fecha >= v_ini AND fecha < v_ini + interval '1 month'
       AND clase_imputacion(tipo, imputacion) IN ('sin_clasificar', 'revisar') GROUP BY 1, 2, 3) x;

  rai := vt - co; rdi := rai - im; rdv := rdi - inv; m3 := m3_mes(p_anio, p_mes);
  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes, 'hay_datos', v_hay AND vt > 0,
    'base', 'Base consolidada de movimientos (lo cobrado y pagado en el mes)',
    'ventas', vt, 'costos', co, 'impuestos', im, 'inversiones', inv, 'financiero_neto', fin,
    'sin_clasificar', sc, 'a_revisar', rv, 'm3', m3,
    'resultado_antes_imp', rai, 'resultado_despues_imp', rdi, 'resultado_despues_inversion', rdv,
    'rentabilidad_antes_imp', CASE WHEN vt > 0 THEN round(rai / vt, 4) END,
    'rentabilidad_despues_imp', CASE WHEN vt > 0 THEN round(rdi / vt, 4) END,
    'rentabilidad_despues_inversion', CASE WHEN vt > 0 THEN round(rdv / vt, 4) END,
    'presion_fiscal', CASE WHEN vt > 0 THEN round(im / vt, 4) END,
    'resultado_m3', CASE WHEN m3 > 0 THEN round(rdi / m3, 2) END,
    'detalle_impuestos', v_imp, 'para_clasificar', v_sc);
END $f$;

-- Tendencia: año analizado y los dos anteriores. Pesos constantes del mes analizado (o el último IPC antes).
CREATE OR REPLACE FUNCTION ind_tendencia(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE b_anio int; b_mes int; a int; m int; r jsonb; fac numeric; v_anios jsonb := '[]'; v_meses jsonb;
  ac_vt numeric; ac_rdi numeric; ac_rai numeric; ac_m3 numeric; ac_vt_c numeric; ac_rdi_c numeric; ac_ok_c boolean; ac_m3_n int;
  n int; sx numeric; sy numeric; sxx numeric; sxy numeric; pend numeric; y numeric;
  v_sin_ipc text[] := '{}'; prev jsonb; v_inter jsonb := '[]'; cur jsonb; m3_c numeric; m3_p numeric; m3_n int;
BEGIN
  SELECT anio, mes INTO b_anio, b_mes FROM ipc_mensual WHERE (anio, mes) <= (p_anio, p_mes) ORDER BY anio DESC, mes DESC LIMIT 1;

  FOR a IN p_anio - 2 .. p_anio LOOP
    v_meses := '[]'; ac_vt := 0; ac_rdi := 0; ac_rai := 0; ac_m3 := 0; ac_vt_c := 0; ac_rdi_c := 0; ac_ok_c := true; ac_m3_n := 0;
    n := 0; sx := 0; sy := 0; sxx := 0; sxy := 0;
    FOR m IN 1 .. CASE WHEN a = p_anio THEN p_mes ELSE 12 END LOOP
      r := ind_resultado_mes(a, m);
      IF NOT (r->>'hay_datos')::boolean THEN CONTINUE; END IF;
      fac := CASE WHEN b_anio IS NOT NULL THEN ind_factor(a, m, b_anio, b_mes) END;
      IF fac IS NULL THEN v_sin_ipc := v_sin_ipc || (a || '-' || lpad(m::text, 2, '0')); END IF;
      v_meses := v_meses || jsonb_build_object('mes', m, 'm3', r->'m3', 'ventas', r->'ventas',
        'resultado_antes_imp', r->'resultado_antes_imp', 'resultado_despues_imp', r->'resultado_despues_imp',
        'rentabilidad_antes_imp', r->'rentabilidad_antes_imp', 'rentabilidad_despues_imp', r->'rentabilidad_despues_imp',
        'presion_fiscal', r->'presion_fiscal',
        'ventas_const', round((r->>'ventas')::numeric * fac, 0), 'resultado_despues_imp_const', round((r->>'resultado_despues_imp')::numeric * fac, 0));
      -- acumulado al mismo mes que el analizado, para comparar años a igual período
      IF m <= p_mes THEN
        ac_vt := ac_vt + (r->>'ventas')::numeric; ac_rdi := ac_rdi + (r->>'resultado_despues_imp')::numeric;
        ac_rai := ac_rai + (r->>'resultado_antes_imp')::numeric; ac_m3 := ac_m3 + coalesce((r->>'m3')::numeric, 0); IF (r->>'m3')::numeric > 0 THEN ac_m3_n := ac_m3_n + 1; END IF;
        IF fac IS NULL THEN ac_ok_c := false;
        ELSE ac_vt_c := ac_vt_c + (r->>'ventas')::numeric * fac; ac_rdi_c := ac_rdi_c + (r->>'resultado_despues_imp')::numeric * fac; END IF;
      END IF;
      -- recta de tendencia de la rentabilidad después de impuestos (mínimos cuadrados, x = mes)
      y := (r->>'rentabilidad_despues_imp')::numeric;
      IF y IS NOT NULL THEN n := n + 1; sx := sx + m; sy := sy + y; sxx := sxx + m * m; sxy := sxy + m * y; END IF;
    END LOOP;
    pend := CASE WHEN n >= 3 AND n * sxx - sx * sx <> 0 THEN (n * sxy - sx * sy) / (n * sxx - sx * sx) END;
    cur := jsonb_build_object('anio', a, 'meses', v_meses, 'meses_con_datos', jsonb_array_length(v_meses),
      'acumulado', jsonb_build_object('hasta_mes', p_mes, 'm3', ac_m3, 'meses_con_m3', ac_m3_n, 'ventas', ac_vt,
        'resultado_antes_imp', ac_rai, 'resultado_despues_imp', ac_rdi,
        'rentabilidad_antes_imp', CASE WHEN ac_vt > 0 THEN round(ac_rai / ac_vt, 4) END,
        'rentabilidad_despues_imp', CASE WHEN ac_vt > 0 THEN round(ac_rdi / ac_vt, 4) END,
        'ventas_const', CASE WHEN ac_ok_c AND ac_vt > 0 THEN round(ac_vt_c, 0) END,
        'resultado_despues_imp_const', CASE WHEN ac_ok_c AND ac_vt > 0 THEN round(ac_rdi_c, 0) END),
      'rentabilidad_promedio', CASE WHEN n > 0 THEN round(sy / n, 4) END,
      'tendencia', jsonb_build_object('pendiente_mensual', round(pend, 5),
        'inicio', CASE WHEN pend IS NOT NULL THEN round((sy - pend * sx) / n + pend * 1, 4) END,
        'fin', CASE WHEN pend IS NOT NULL THEN round((sy - pend * sx) / n + pend * (CASE WHEN a = p_anio THEN p_mes ELSE 12 END), 4) END,
        'sentido', CASE WHEN pend IS NULL THEN NULL WHEN pend > 0.0005 THEN 'mejora' WHEN pend < -0.0005 THEN 'empeora' ELSE 'estable' END));
    v_anios := v_anios || cur;
    -- comparación con el año anterior, mismo período
    IF prev IS NOT NULL AND (prev->'acumulado'->>'ventas')::numeric > 0 AND (cur->'acumulado'->>'ventas')::numeric > 0 THEN
      -- m³: sólo los meses que tienen dato en los dos años (a 2025 le faltan ene-may)
      SELECT sum((c->>'m3')::numeric), sum((q->>'m3')::numeric), count(*) INTO m3_c, m3_p, m3_n
        FROM jsonb_array_elements(cur->'meses') c JOIN jsonb_array_elements(prev->'meses') q ON c->>'mes' = q->>'mes'
       WHERE (c->>'mes')::int <= p_mes AND (c->>'m3')::numeric > 0 AND (q->>'m3')::numeric > 0;
      v_inter := v_inter || jsonb_build_object('anio', a, 'contra', a - 1, 'hasta_mes', p_mes,
        'm3_var', CASE WHEN m3_p > 0 THEN round(m3_c / m3_p - 1, 4) END, 'm3_meses_comparados', m3_n,
        'rentabilidad_dif_pp', round(((cur->'acumulado'->>'rentabilidad_despues_imp')::numeric
                                    - (prev->'acumulado'->>'rentabilidad_despues_imp')::numeric) * 100, 2),
        'ventas_reales_var', CASE WHEN (prev->'acumulado'->>'ventas_const') IS NOT NULL AND (cur->'acumulado'->>'ventas_const') IS NOT NULL
                    THEN round((cur->'acumulado'->>'ventas_const')::numeric / (prev->'acumulado'->>'ventas_const')::numeric - 1, 4) END,
        'resultado_real_var', CASE WHEN (prev->'acumulado'->>'resultado_despues_imp_const')::numeric > 0 AND (cur->'acumulado'->>'resultado_despues_imp_const') IS NOT NULL
                    THEN round((cur->'acumulado'->>'resultado_despues_imp_const')::numeric / (prev->'acumulado'->>'resultado_despues_imp_const')::numeric - 1, 4) END);
    END IF;
    prev := cur;
  END LOOP;

  RETURN jsonb_build_object('anio', p_anio, 'mes', p_mes,
    'base_pesos', CASE WHEN b_anio IS NOT NULL THEN jsonb_build_object('anio', b_anio, 'mes', b_mes) END,
    'anios', v_anios, 'interanual', v_inter, 'meses_sin_ipc', to_jsonb(v_sin_ipc));
END $f$;

-- api_indicadores: lo mismo que en 07 más "resultado" (mes y serie del año) y "tendencia".
-- La versión de 07 queda como ind_indicadores_base y esta la envuelve.
DO $d$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'ind_indicadores_base') THEN
    ALTER FUNCTION api_indicadores(int, int) RENAME TO ind_indicadores_base;
  END IF;
END $d$;

CREATE OR REPLACE FUNCTION api_indicadores(p_anio int DEFAULT 2026, p_mes int DEFAULT 9) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE base jsonb; res jsonb; ten jsonb; serie jsonb := '[]'; m int; r jsonb; falt jsonb; sin_ipc jsonb;
BEGIN
  base := ind_indicadores_base(p_anio, p_mes);
  res := ind_resultado_mes(p_anio, p_mes);
  FOR m IN 1..p_mes LOOP
    r := ind_resultado_mes(p_anio, m);
    IF (r->>'hay_datos')::boolean THEN
      serie := serie || jsonb_build_object('mes', m, 'ventas', r->'ventas', 'resultado_despues_imp', r->'resultado_despues_imp',
        'rentabilidad_antes_imp', r->'rentabilidad_antes_imp', 'rentabilidad_despues_imp', r->'rentabilidad_despues_imp',
        'rentabilidad_despues_inversion', r->'rentabilidad_despues_inversion', 'presion_fiscal', r->'presion_fiscal');
    END IF;
  END LOOP;
  ten := ind_tendencia(p_anio, p_mes);

  falt := coalesce(base->'faltantes', '[]');
  IF jsonb_array_length(res->'para_clasificar') > 0 THEN
    falt := falt || jsonb_build_object('tipo', 'imputacion', 'texto', 'Imputaciones sin clasificar o a revisar del mes: ' ||
      (SELECT string_agg(x->>'imputacion', ', ') FROM jsonb_array_elements(res->'para_clasificar') x)); END IF;
  sin_ipc := ten->'meses_sin_ipc';
  IF jsonb_array_length(sin_ipc) > 0 THEN
    falt := falt || jsonb_build_object('tipo', 'ipc', 'texto', 'IPC de ' || (sin_ipc->>0) || ' a ' || (sin_ipc->>(jsonb_array_length(sin_ipc) - 1)) ||
      ' (para comparar importes entre años en pesos constantes; las rentabilidades y los m³ ya se comparan)'); END IF;

  RETURN base || jsonb_build_object('resultado', jsonb_build_object('actual', res, 'meses', serie), 'tendencia', ten, 'faltantes', falt);
END $f$;

-- Auditor: clasificar una imputación {patron, tipo?, clase, nota?} · {patron, tipo?, borrar: true}
CREATE OR REPLACE FUNCTION clasif_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_pat text := nullif(trim(p->>'patron'), ''); v_tipo text := coalesce(nullif(p->>'tipo', ''), '*');
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF v_pat IS NULL OR v_tipo NOT IN ('*','INGRESOS','EGRESOS') THEN RETURN jsonb_build_object('ok', false, 'error', 'Falta la imputación'); END IF;
  IF coalesce((p->>'borrar')::boolean, false) THEN
    DELETE FROM clasif_imputaciones WHERE patron = v_pat AND tipo = v_tipo;
  ELSIF p->>'clase' NOT IN ('venta','costo','impuesto','inversion','financiero','excluir','revisar') OR p->>'clase' IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Clase: venta, costo, impuesto, inversion, financiero, excluir o revisar');
  ELSE
    INSERT INTO clasif_imputaciones(patron, tipo, clase, orden, nota, cargado_por)
    VALUES (v_pat, v_tipo, p->>'clase', 5, nullif(p->>'nota', ''), (yo->>'id')::int)   -- lo del auditor gana sobre lo de fábrica
    ON CONFLICT (patron, tipo) DO UPDATE SET clase = EXCLUDED.clase, nota = EXCLUDED.nota, orden = 5,
      cargado_por = EXCLUDED.cargado_por, actualizado_en = now();
  END IF;
  RETURN jsonb_build_object('ok', true, 'clasificacion',
    (SELECT jsonb_agg(jsonb_build_object('patron', patron, 'tipo', tipo, 'clase', clase, 'nota', nota) ORDER BY orden, patron) FROM clasif_imputaciones));
END $f$;

-- Comparación MVM vs CPN² (de 10): ahora con nuestro beneficio y rentabilidad después de impuestos
CREATE OR REPLACE FUNCTION comparacion_mvm_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE r record; pe jsonb; mep numeric; vc record; n_m3 numeric; fila jsonb := '[]'; rs jsonb;
BEGIN
  SELECT * INTO r FROM mvm_resultados_mes WHERE anio = p_anio AND mes = p_mes;
  SELECT cotizacion INTO mep FROM dolar_mep WHERE anio = p_anio AND mes = p_mes;
  SELECT * INTO vc FROM mvm_venta_combustible(p_anio, p_mes);
  SELECT sum(m3) INTO n_m3 FROM ventas_volumen WHERE anio = p_anio AND mes = p_mes;
  pe := ind_equilibrio_mes(p_anio, p_mes);
  rs := ind_resultado_mes(p_anio, p_mes);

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
      CASE WHEN mep > 0 AND (rs->>'hay_datos')::boolean THEN round((rs->>'resultado_antes_imp')::numeric / mep, 0) END,
      'CPN²: ventas − costos de la base consolidada, sin préstamos, cuotas ni socios, pasado a USD con el MEP del mes'),
    jsonb_build_array('Beneficio después de impuestos', 'USD', round(r.beneficio_neto_usd, 0),
      CASE WHEN mep > 0 AND (rs->>'hay_datos')::boolean THEN round((rs->>'resultado_despues_imp')::numeric / mep, 0) END,
      'CPN²: beneficio antes de impuestos − AFIP, IVA, IIBB, Rentas, imp. al cheque y retenciones'),
    jsonb_build_array('Rentabilidad antes de impuestos', '%', round(r.rentabilidad_antes_imp * 100, 2),
      round((rs->>'rentabilidad_antes_imp')::numeric * 100, 2), 'MVM cuenta los préstamos no bancarios como ingreso; CPN² no'),
    jsonb_build_array('Rentabilidad después de impuestos', '%', round(r.rentabilidad_neta * 100, 2),
      round((rs->>'rentabilidad_despues_imp')::numeric * 100, 2), 'Resultado después de impuestos / ventas (CPN²) o / ingresos (MVM)')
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

REVOKE EXECUTE ON FUNCTION clase_imputacion(text, text), m3_mes(int, int), ind_resultado_mes(int, int), ind_tendencia(int, int),
  ind_indicadores_base(int, int), comparacion_mvm_mes(int, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION api_indicadores(int, int), clasif_guardar(text, jsonb) TO portal_api;

COMMIT;
