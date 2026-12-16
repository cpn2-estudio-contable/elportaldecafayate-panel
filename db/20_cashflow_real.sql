-- 20 · Cash flow del panel de Administración armado con la base real (lo que cargan los operarios + lo migrado).
-- Septiembre 2026 queda como estaba (cashflow_semanal, planilla del informe de MVM). Desde octubre, api_datos arma el
-- cash flow solo, con las mismas líneas, y dice de dónde sale cada importe: migrado (planillas), nuevo (cargado en la
-- plataforma) o banco (extracto). Correr como portal_owner después de 19_carga_manual.sql (se puede volver a correr).
BEGIN;

-- A qué línea del cash flow va lo que se le paga a cada tercero (depósitos de caja y pagos desde el banco).
-- Lo que queda en NULL no entra (cuenta propia: es un pase; socio: ya está como movimiento de administración).
ALTER TABLE terceros ADD COLUMN IF NOT EXISTS linea_cf text;
UPDATE terceros SET linea_cf = 'Compra combustible'
 WHERE linea_cf IS NULL AND (tipo = 'proveedor' OR nombre ILIKE 'Servicio San Roque%');
UPDATE terceros SET linea_cf = 'Pago préstamo NO BANCARIO'
 WHERE linea_cf IS NULL AND tipo = 'acreedor' AND nombre NOT ILIKE 'Servicio San Roque%';

-- Las líneas del cash flow, en el orden del informe. clase: si, ing, ting, egr, tegr, ro, fin, tfin, sf
CREATE OR REPLACE FUNCTION cf_plantilla() RETURNS TABLE(orden int, concepto text, clase text, origen text)
LANGUAGE sql IMMUTABLE AS $f$
  VALUES (0, 'SALDO INICIAL CAJA/BANCOS', 'si', NULL),
    (1, 'Ventas en efectivo', 'ing', 'Portal'),
    (2, 'Cobranzas PAYWAY (tarjetas crédito/débito)', 'ing', 'Bancario'),
    (3, 'Cobranza QR PAYWAY', 'ing', 'Bancario'),
    (4, 'Cobranza MERCADO PAGO (Transferencia y QR)', 'ing', 'Bancario'),
    (5, 'Cobranza por TRANSFERENCIA (clientes)', 'ing', 'Bancario'),
    (6, 'Cobranza Ventas con Remito (cuenta corriente)', 'ing', 'Bancario y Portal'),
    (7, 'Ventas tienda/lubricantes', 'ing', 'Portal'),
    (8, 'Otros ingresos', 'ing', 'Bancario y Portal'),
    (9, 'TOTAL INGRESOS', 'ting', NULL),
    (10, 'Compra combustible', 'egr', 'Bancario y Portal'),
    (11, 'Compra tienda/lubricantes', 'egr', 'Portal'),
    (12, 'Sueldos + Cargas Sociales', 'egr', 'Bancario y Portal'),
    (13, 'Servicios (luz,agua,teléfono)', 'egr', 'Portal'),
    (14, 'Flete', 'egr', 'Portal'),
    (15, 'Camión propio', 'egr', 'Portal'),
    (16, 'Honorarios', 'egr', 'Bancario y Portal'),
    (17, 'Mantenimiento', 'egr', 'Portal'),
    (18, 'Seguro', 'egr', 'Bancario y Portal'),
    (19, 'Cheque p/cámara', 'egr', 'Bancario'),
    (20, 'Varios', 'egr', 'Bancario y Portal'),
    (21, 'Gastos bancarios', 'egr', 'Bancario y Portal'),
    (22, 'Proyecto de Inversión', 'egr', 'Portal'),
    (23, 'Cambio de Imagen REFIPLUS', 'egr', 'Portal'),
    (24, 'Impuestos', 'egr', 'Bancario y Portal'),
    (25, 'TOTAL EGRESOS', 'tegr', NULL),
    (26, 'RESULTADO OPERATIVO', 'ro', NULL),
    (27, 'Préstamos recibidos', 'fin', 'Bancario y Portal'),
    (28, 'Préstamos otorgados a 3°', 'fin', 'Portal'),
    (29, 'Devolución préstamo otorgado a 3°', 'fin', 'Portal'),
    (30, 'Pago préstamo BANCARIO', 'fin', 'Bancario y Portal'),
    (31, 'Pago préstamo NO BANCARIO', 'fin', 'Portal'),
    (32, 'Aportes / Retiros socios', 'fin', 'Portal'),
    (33, 'MOVIMIENTOS FINANCIEROS', 'tfin', NULL),
    (34, 'SALDO FINAL CAJA/BANCOS', 'sf', NULL)
$f$;

-- nombre de línea de conceptos_carga.linea_cf / terceros.linea_cf -> línea de la plantilla
CREATE OR REPLACE FUNCTION cf_linea(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $f$
  SELECT CASE upper(trim(p))
    WHEN 'PRÉSTAMOS OTORGADOS' THEN 'Préstamos otorgados a 3°'
    WHEN 'DEVOLUCIÓN PRÉSTAMO OTORGADO' THEN 'Devolución préstamo otorgado a 3°'
    WHEN 'PAGO PRÉSTAMO NO BANCARIO' THEN 'Pago préstamo NO BANCARIO'
    WHEN 'COBRANZAS CUENTA CORRIENTE' THEN 'Cobranza Ventas con Remito (cuenta corriente)'
    ELSE coalesce((SELECT t.concepto FROM cf_plantilla() t WHERE upper(t.concepto) = upper(trim(p))), 'Varios') END
$f$;

-- movimiento del extracto que nadie justificó en la plataforma -> línea del cash flow (NULL = no entra: pase interno)
CREATE OR REPLACE FUNCTION cf_linea_banco(p_grupo text, p_subgrupo text, p_importe numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $f$
  SELECT CASE
    WHEN p_grupo = 'depositos_efectivo' THEN NULL                         -- es la caja que entra al banco
    WHEN p_subgrupo = 'Cuenta propia' THEN NULL
    WHEN p_grupo = 'tarjetas' THEN 'Cobranzas PAYWAY (tarjetas crédito/débito)'
    WHEN p_grupo = 'qr_billeteras' AND p_subgrupo ILIKE 'Mercado Pago%' THEN 'Cobranza MERCADO PAGO (Transferencia y QR)'
    WHEN p_grupo = 'qr_billeteras' THEN 'Cobranza QR PAYWAY'
    WHEN p_grupo = 'transferencias_recibidas' THEN 'Cobranza por TRANSFERENCIA (clientes)'
    WHEN p_grupo = 'pago_combustible' THEN 'Compra combustible'
    WHEN p_grupo = 'sueldos' THEN 'Sueldos + Cargas Sociales'
    WHEN p_grupo = 'impuestos' THEN 'Impuestos'
    WHEN p_grupo = 'comisiones_gastos' THEN 'Gastos bancarios'
    WHEN p_grupo = 'prestamos' AND p_importe > 0 THEN 'Préstamos recibidos'
    WHEN p_grupo = 'prestamos' THEN 'Pago préstamo BANCARIO'
    WHEN p_grupo = 'cheques' AND p_importe < 0 THEN 'Cheque p/cámara'
    WHEN p_importe > 0 THEN 'Otros ingresos'
    ELSE 'Varios' END
$f$;

-- Cash flow de un mes con la base real. Semanas: 1–7, 8–14, 15–21, 22–28 y 29 a fin de mes.
-- Cada fila: {c, t, w[5], f, o:{mig, nuevo, banco}}. Para no contar dos veces:
--   * movimientos: los de un concepto con línea (DEPÓSITO, pases y ajustes no tienen: son internos);
--   * depósitos y pagos desde el banco: sólo a terceros con línea (combustible, préstamos no bancarios);
--   * extracto: sólo lo que no está vinculado a un registro de la plataforma (si está vinculado, cuenta el registro).
CREATE OR REPLACE FUNCTION cashflow_real(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE d0 date := make_date(p_anio, p_mes, 1); d1 date; ult int; v_si numeric := 0; v_banco numeric; r record;
  filas jsonb := '[]'; acum numeric[] := array[0,0,0,0,0]; ing numeric[] := array[0,0,0,0,0]; egr numeric[] := array[0,0,0,0,0];
  fin numeric[] := array[0,0,0,0,0]; w numeric[]; i int; tot jsonb; agg jsonb;
BEGIN
  d1 := (d0 + interval '1 month')::date - 1; ult := extract(day FROM d1);
  -- saldo inicial: cajas con saldo + último saldo de cada cuenta bancaria antes del 1°
  SELECT coalesce(sum(caja_saldo_al(id, d0)), 0) INTO v_si FROM fuentes WHERE lleva_saldo;
  SELECT coalesce(sum(s), 0) INTO v_banco FROM (
    SELECT DISTINCT ON (banco, cuenta) saldo s FROM banco_movimientos WHERE fecha < d0 AND saldo IS NOT NULL ORDER BY banco, cuenta, fecha DESC, orden DESC, id DESC) x;
  v_si := v_si + v_banco;

  -- todo lo que entra al cash flow del mes: {linea: {w:[5 semanas], o:{mig, nuevo, banco}}}
  WITH fl AS (
    SELECT cf_linea(c.linea_cf) linea, m.fecha, m.importe, CASE WHEN m.lote_id IS NOT NULL THEN 'mig' ELSE 'nuevo' END src
      FROM movimientos m JOIN conceptos_carga c ON c.id = m.concepto_id
     WHERE m.estado <> 'anulado' AND m.fecha BETWEEN d0 AND d1 AND c.linea_cf IS NOT NULL
    UNION ALL
    SELECT cf_linea(t.linea_cf), d.fecha, -abs(d.importe), CASE WHEN d.lote_id IS NOT NULL THEN 'mig' ELSE 'nuevo' END
      FROM depositos d JOIN terceros t ON t.id = d.tercero_id
     WHERE coalesce(d.estado, '') <> 'anulado' AND d.fecha BETWEEN d0 AND d1 AND t.linea_cf IS NOT NULL
    UNION ALL
    SELECT cf_linea_banco(b.grupo, b.subgrupo, b.importe), b.fecha, b.importe, 'banco'
      FROM banco_movimientos b
     WHERE b.fecha BETWEEN d0 AND d1 AND NOT EXISTS (SELECT 1 FROM banco_conciliacion k WHERE k.banco_mov_id = b.id)),
  f2 AS (SELECT linea, least(5, (extract(day FROM fecha)::int + 6) / 7) sem, importe, src FROM fl WHERE linea IS NOT NULL)
  SELECT (SELECT coalesce(jsonb_object_agg(linea, jsonb_build_object(
            'w', (SELECT jsonb_agg(coalesce((SELECT sum(importe) FROM f2 y WHERE y.linea = l.linea AND y.sem = s), 0) ORDER BY s) FROM generate_series(1, 5) s),
            'o', jsonb_build_object('mig', coalesce((SELECT sum(importe) FROM f2 y WHERE y.linea = l.linea AND y.src = 'mig'), 0),
                                    'nuevo', coalesce((SELECT sum(importe) FROM f2 y WHERE y.linea = l.linea AND y.src = 'nuevo'), 0),
                                    'banco', coalesce((SELECT sum(importe) FROM f2 y WHERE y.linea = l.linea AND y.src = 'banco'), 0)))), '{}')
            FROM (SELECT DISTINCT linea FROM f2) l),
         jsonb_build_object('mig', coalesce(sum(abs(importe)) FILTER (WHERE src = 'mig'), 0), 'nuevo', coalesce(sum(abs(importe)) FILTER (WHERE src = 'nuevo'), 0),
                            'banco', coalesce(sum(abs(importe)) FILTER (WHERE src = 'banco'), 0))
    INTO agg, tot FROM f2;

  FOR r IN SELECT p.orden, p.concepto, p.clase, p.origen FROM cf_plantilla() p ORDER BY p.orden LOOP
    w := coalesce(ARRAY(SELECT jsonb_array_elements_text(agg->r.concepto->'w')::numeric), array[0,0,0,0,0]);
    IF cardinality(w) = 0 THEN w := array[0,0,0,0,0]; END IF;
    IF r.clase = 'ing' THEN FOR i IN 1..5 LOOP ing[i] := ing[i] + w[i]; END LOOP;
    ELSIF r.clase = 'egr' THEN FOR i IN 1..5 LOOP egr[i] := egr[i] + w[i]; END LOOP;
    ELSIF r.clase = 'fin' THEN FOR i IN 1..5 LOOP fin[i] := fin[i] + w[i]; END LOOP;
    ELSIF r.clase = 'ting' THEN w := ing;
    ELSIF r.clase = 'tegr' THEN w := egr;
    ELSIF r.clase = 'ro' THEN w := array[ing[1]+egr[1], ing[2]+egr[2], ing[3]+egr[3], ing[4]+egr[4], ing[5]+egr[5]];
    ELSIF r.clase = 'tfin' THEN w := fin;
    ELSIF r.clase = 'si' THEN w := array[v_si, 0, 0, 0, 0];
    ELSIF r.clase = 'sf' THEN
      w := array[0,0,0,0,0];
      FOR i IN 1..5 LOOP w[i] := v_si + (SELECT sum(ing[k] + egr[k] + fin[k]) FROM generate_series(1, i) k); END LOOP;
    END IF;
    filas := filas || jsonb_build_array(jsonb_build_object('c', r.concepto, 'w', to_jsonb(w), 'f', coalesce(r.origen, ''),
      't', CASE WHEN r.clase = 'si' THEN v_si WHEN r.clase = 'sf' THEN w[5] ELSE (SELECT sum(x) FROM unnest(w) x) END)
      || CASE WHEN r.clase IN ('ing','egr','fin') THEN jsonb_build_object('o', coalesce(agg->r.concepto->'o', '{"mig":0,"nuevo":0,"banco":0}')) ELSE '{}' END);
  END LOOP;

  RETURN jsonb_build_object('cf', filas, 'origen', tot,
    'semanas', jsonb_build_array('1–7', '8–14', '15–21', '22–28', '29–' || ult),
    'cobertura', jsonb_build_object(
      'dias', least(ult, greatest(0, hoy_ar() - d0 + 1)),
      'cierres', (SELECT count(DISTINCT fecha) FROM cierres_turno WHERE estado <> 'anulado' AND fecha BETWEEN d0 AND d1),
      'banco', (SELECT coalesce(jsonb_object_agg(banco, n), '{}') FROM (SELECT banco, count(DISTINCT fecha) n FROM banco_movimientos WHERE fecha BETWEEN d0 AND d1 GROUP BY banco) x),
      'migrado_hasta', (SELECT max(fecha) FROM movimientos WHERE lote_id IS NOT NULL AND estado <> 'anulado' AND fecha BETWEEN d0 AND d1),
      'nuevo_desde', (SELECT min(fecha) FROM movimientos WHERE lote_id IS NULL AND estado <> 'anulado' AND fecha BETWEEN d0 AND d1),
      'saldo_banco_inicial', v_banco));
END $f$;

-- api_datos: igual que antes, más el período. Si el mes está en cashflow_semanal (septiembre, planilla del informe) se usa
-- esa; si no, el cash flow real.
CREATE OR REPLACE FUNCTION api_datos(p_anio integer DEFAULT 2026, p_mes integer DEFAULT 9) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE planilla boolean; real jsonb; v_cf jsonb;
BEGIN
  planilla := EXISTS (SELECT 1 FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1));
  IF planilla THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('c', concepto, 't', total, 'w', to_jsonb(semanas), 'f', coalesce(origen,'')) ORDER BY orden), '[]')
      INTO v_cf FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1);
  ELSE
    real := cashflow_real(p_anio, p_mes); v_cf := real->'cf';
  END IF;
  RETURN jsonb_build_object(
    'cf', v_cf,
    'periodo', jsonb_build_object('anio', p_anio, 'mes', p_mes, 'modo', CASE WHEN planilla THEN 'planilla' ELSE 'real' END,
       'semanas', CASE WHEN planilla THEN '["Sem 36","Sem 37","Sem 38","Sem 39","Sem 40"]'::jsonb ELSE real->'semanas' END,
       'origen', real->'origen', 'cobertura', real->'cobertura', 'hoy', hoy_ar(),
       'meses', (SELECT jsonb_agg(jsonb_build_object('anio', extract(year FROM m)::int, 'mes', extract(month FROM m)::int) ORDER BY m DESC)
                   FROM generate_series(date '2026-09-01', date_trunc('month', hoy_ar())::date, interval '1 month') m)),
    'ppto', (SELECT coalesce(jsonb_object_agg(tipo, v), '{}') FROM
              (SELECT tipo, jsonb_agg(importe ORDER BY mes) v FROM presupuesto WHERE anio = p_anio GROUP BY tipo) x),
    'cat', (SELECT coalesce(jsonb_object_agg(concepto, v), '{}') FROM
              (SELECT concepto, jsonb_agg(importe ORDER BY mes) v FROM conceptos_mensuales WHERE anio = p_anio GROUP BY concepto) x),
    'src', (SELECT coalesce(jsonb_object_agg(mes::text, v), '{}') FROM
              (SELECT mes, jsonb_object_agg(fuente_importada(fuente), valor) v FROM cobertura_fuentes WHERE anio = p_anio GROUP BY mes) x),
    'mov', (SELECT coalesce(jsonb_agg(jsonb_build_object('d', to_char(m.fecha,'DD/MM'), 'c', m.concepto, 'i', m.importe,
              'imp', m.imputacion, 'cat', m.categoria,
              'src', CASE WHEN m.cargado_por IS NULL
                          THEN 'Importado · ' || coalesce(f.nombre_importado, f.nombre, 'sin fuente')
                          ELSE f.nombre END,
              'e', m.estado,
              'a', autor_json(m.cargado_por, m.lote_id)->>'nombre',
              'o', CASE WHEN m.lote_id IS NOT NULL THEN 'mig' ELSE 'nuevo' END) ORDER BY m.id), '[]')
            FROM movimientos m LEFT JOIN fuentes f ON f.id = m.fuente_id
            WHERE extract(year FROM m.fecha) = p_anio AND extract(month FROM m.fecha) = p_mes AND m.estado <> 'anulado'),
    'autoria', autoria_mes(p_anio, p_mes),
    'informe', (SELECT informe_json(i) FROM informes_mensuales i
                WHERE i.estado = 'publicado' AND (i.anio, i.mes) <= (p_anio, p_mes)
                ORDER BY i.anio DESC, i.mes DESC, i.actualizado_en DESC LIMIT 1)
  );
END $f$;

REVOKE ALL ON FUNCTION cashflow_real(int, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cashflow_real(int, int) TO portal_api;

COMMIT;
