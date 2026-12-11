-- CPN² · El Portal de Cafayate · datos del tablero Power BI de MVM Consultora
-- Migración aditiva. Se corre como portal_owner, después de 08_autoria_informes.sql.
--
-- MVM llevó el análisis económico en un tablero Power BI (ene-2024 a oct-2026). Acá quedan sus datos tal cual,
-- con autor = lote 3 "Tablero Power BI MVM Consultora", para que el estudio siga la serie desde noviembre 2026:
--   · mvm_movimientos   la BASE CONSOLIDADA (cada ingreso/egreso con imputación, unidad de negocio y fuente)
--   · dolar_mep         cotización mensual del dólar MEP con la que MVM pasaba todo a USD
--   · ipm_mensual       índice de precios mayoristas (base dic-2015 = 100) que usaba MVM
--   · mvm_ventas_m3     m³ vendidos por producto y mes
--   · mvm_resultados    las medidas del tablero por mes (beneficio, rentabilidad, punto de equilibrio, etc.)
--   · mvm_cf_tablero    el cash flow semanal del tablero (en millones de pesos, como lo mostraban)
-- Los datos se cargan con tools/powerbi_mvm.py (lee el tablero publicado y lo inserta; se puede volver a correr).
-- No tocan las tablas del panel (movimientos, cashflow_semanal, ...): son la historia de la consultora.

BEGIN;

INSERT INTO lotes_carga(id, tipo, descripcion, responsable, fuente_original, creado_en) VALUES
 (3, 'importacion',
  'Datos del tablero Power BI de MVM Consultora: base consolidada de ingresos y egresos ene-2024 a oct-2026, dólar MEP, IPM, m³ vendidos, resultados mensuales y cash flow semanal',
  'Tablero Power BI MVM Consultora',
  'app.powerbi.com · tablero publicado "EL PORTAL DE CAFAYATE" (link del Informe Ejecutivo Octubre 2026)', now())
ON CONFLICT (id) DO NOTHING;
SELECT setval('lotes_carga_id_seq', greatest((SELECT max(id) FROM lotes_carga), 1));

CREATE TABLE IF NOT EXISTS mvm_movimientos (
  id bigserial PRIMARY KEY,
  fecha date NOT NULL,
  tipo text NOT NULL CHECK (tipo IN ('INGRESOS','EGRESOS')),
  imputacion text,
  descripcion text,
  categoria_producto text,
  unidad_negocio text,                   -- PLAYA / REFISHOP / PROYECTO / CAMIÓN PROPIO
  fuente_original text,                  -- planilla de la que salió (BASE VIVIANA, Base Emiliano, Extracto Bancario...)
  importe numeric(16,2) NOT NULL,        -- positivo, el signo lo da el tipo (como en el tablero)
  cantidad int NOT NULL DEFAULT 1,       -- filas iguales del tablero agrupadas en una
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  CONSTRAINT mvm_movimientos_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS mvm_movimientos_fecha_idx ON mvm_movimientos(fecha);
CREATE INDEX IF NOT EXISTS mvm_movimientos_imp_idx ON mvm_movimientos(imputacion);

CREATE TABLE IF NOT EXISTS dolar_mep (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  cotizacion numeric(12,2) NOT NULL CHECK (cotizacion > 0),
  fuente text NOT NULL DEFAULT 'dolarhistorico.com · dólar MEP',
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (anio, mes),
  CONSTRAINT dolar_mep_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS ipm_mensual (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  indice numeric(14,4) NOT NULL CHECK (indice > 0),   -- IPM base dic-2015 = 100
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  PRIMARY KEY (anio, mes),
  CONSTRAINT ipm_mensual_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS mvm_ventas_m3 (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  producto text NOT NULL,                -- Super M, Nafta PM, Diesel M, Diesel PM
  m3 numeric(12,2) NOT NULL,
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  PRIMARY KEY (anio, mes, producto),
  CONSTRAINT mvm_ventas_m3_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS mvm_resultados (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  indicador text NOT NULL,               -- nombre de la medida del tablero (beneficio_despues_impuestos_dolar, ...)
  valor numeric(20,6),
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  PRIMARY KEY (anio, mes, indicador),
  CONSTRAINT mvm_resultados_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS mvm_cf_tablero (
  periodo int NOT NULL,                  -- AAAAMM
  bloque text NOT NULL,                  -- TABLA, SEMANA, SALDO, RUBRO, CANAL, KPI1..5, ...
  orden int,
  etiqueta text,
  importe numeric(20,4),
  pct numeric,
  importe2 numeric(20,4),
  texto text,
  sub text,
  lote_id int REFERENCES lotes_carga(id) DEFAULT 3
);
CREATE INDEX IF NOT EXISTS mvm_cf_tablero_periodo_idx ON mvm_cf_tablero(periodo, bloque);

-- Resultados mensuales en USD (los del informe ejecutivo), listos para el panel y el asistente.
CREATE OR REPLACE VIEW mvm_resultados_mes AS
SELECT anio, mes,
  max(valor) FILTER (WHERE indicador = 'Suma_m3')                              AS m3,
  max(valor) FILTER (WHERE indicador = 'Ingresos')                             AS ingresos_ars,
  max(valor) FILTER (WHERE indicador = 'Ingresos_dolar')                       AS ingresos_usd,
  max(valor) FILTER (WHERE indicador = 'costos_variables_dolar')               AS costos_variables_usd,
  max(valor) FILTER (WHERE indicador = 'costos_fijos_dolar')                   AS costos_fijos_usd,
  max(valor) FILTER (WHERE indicador = 'Impuestos_dolar')                      AS impuestos_usd,
  max(valor) FILTER (WHERE indicador = 'beneficio_antes_impuestos_dolar')      AS beneficio_antes_imp_usd,
  max(valor) FILTER (WHERE indicador = 'rentabilidad_antes_impuestos_dolar')   AS rentabilidad_antes_imp,
  max(valor) FILTER (WHERE indicador = 'beneficio_despues_impuestos_dolar')    AS beneficio_neto_usd,
  max(valor) FILTER (WHERE indicador = 'rentabilidad_despues_impuestos_dolar') AS rentabilidad_neta,
  max(valor) FILTER (WHERE indicador = 'proyecto_inversion_dolar')             AS inversion_usd,
  max(valor) FILTER (WHERE indicador = 'beneficio_despues_proyecto_inversion_dolar') AS beneficio_final_usd,
  max(valor) FILTER (WHERE indicador = 'rentabilidad_despues_inversion_dolar') AS rentabilidad_final,
  max(valor) FILTER (WHERE indicador = 'punto_equilibrio_m3_dolar')            AS punto_equilibrio_m3,
  max(valor) FILTER (WHERE indicador = 'precio_por_m3_dolar')                  AS precio_m3_usd
FROM mvm_resultados GROUP BY anio, mes;

-- Serie histórica para el panel: resultados por mes + acumulados del año. Ve quien ve reportes.
CREATE OR REPLACE FUNCTION mvm_historico(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_reportes')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true,
    'autor', autor_json(NULL, 3),
    'meses', (SELECT coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object(
                 'mep', (SELECT cotizacion FROM dolar_mep d WHERE d.anio = r.anio AND d.mes = r.mes),
                 'beneficio_neto_acum_usd', sum(r.beneficio_neto_usd) OVER w,
                 'beneficio_antes_imp_acum_usd', sum(r.beneficio_antes_imp_usd) OVER w,
                 'm3_acum', sum(r.m3) OVER w) ORDER BY r.anio, r.mes), '[]')
              FROM mvm_resultados_mes r
              WHERE (p->>'anio' IS NULL OR r.anio = (p->>'anio')::int)
              WINDOW w AS (PARTITION BY r.anio ORDER BY r.mes)),
    'ventas_m3', (SELECT coalesce(jsonb_agg(jsonb_build_object('anio', anio, 'mes', mes, 'producto', producto, 'm3', m3)
                  ORDER BY anio, mes, producto), '[]') FROM mvm_ventas_m3 WHERE (p->>'anio' IS NULL OR anio = (p->>'anio')::int)));
END $f$;

-- autoría del mes: suma los datos de MVM
CREATE OR REPLACE FUNCTION autoria_mes(p_anio int, p_mes int) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH x AS (
    SELECT 'movimientos' dato, cargado_por, lote_id, count(*) n, max(creado_en) ultima FROM movimientos
     WHERE extract(year FROM fecha) = p_anio AND extract(month FROM fecha) = p_mes AND estado <> 'anulado' GROUP BY 2, 3
    UNION ALL SELECT 'cashflow_semanal', cargado_por, lote_id, count(*), max(cargado_en) FROM cashflow_semanal
     WHERE periodo = make_date(p_anio, p_mes, 1) GROUP BY 2, 3
    UNION ALL SELECT 'conceptos_mensuales', cargado_por, lote_id, count(*), max(cargado_en) FROM conceptos_mensuales
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'presupuesto', cargado_por, lote_id, count(*), max(cargado_en) FROM presupuesto
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'cobertura_fuentes', cargado_por, lote_id, count(*), max(cargado_en) FROM cobertura_fuentes
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'ipc', cargado_por, lote_id, count(*), max(actualizado_en) FROM ipc_mensual
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'informe', cargado_por, lote_id, count(*), max(actualizado_en) FROM informes_mensuales
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'mvm_movimientos', cargado_por, lote_id, sum(cantidad), NULL::timestamptz FROM mvm_movimientos
     WHERE fecha >= make_date(p_anio, p_mes, 1) AND fecha < make_date(p_anio, p_mes, 1) + interval '1 month' GROUP BY 2, 3
    UNION ALL SELECT 'mvm_resultados', cargado_por, lote_id, count(*), NULL FROM mvm_resultados
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3
    UNION ALL SELECT 'dolar_mep', cargado_por, lote_id, count(*), max(actualizado_en) FROM dolar_mep
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3)
  SELECT coalesce(jsonb_agg(jsonb_build_object('dato', dato, 'n', n, 'ultima', ultima,
           'autor', autor_json(cargado_por, lote_id)) ORDER BY dato, n DESC), '[]') FROM x
$f$;

REVOKE EXECUTE ON FUNCTION mvm_historico(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mvm_historico(text, jsonb) TO portal_api;

COMMIT;
