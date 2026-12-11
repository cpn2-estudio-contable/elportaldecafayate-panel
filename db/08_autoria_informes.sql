-- CPN² · El Portal de Cafayate · autoría de los datos + informes mensuales
-- Migración aditiva (no borra nada). Se corre como portal_owner, después de 07_ciclo_caja.sql.
--
-- 1) AUTORÍA. Todo dato del panel tiene que decir quién lo cargó:
--    · cargado_por = usuario del panel que lo cargó (lo pone cada función de carga con la sesión), o
--    · lote_id     = lote de migración/importación (lo que vino de las planillas y del tablero de la consultora,
--                    antes de que existiera el panel).
--    Lo ya cargado queda en el lote 1 "Migración de datos". Si después se identifica quién hizo esa carga,
--    el auditor le asigna el usuario al lote (lote_asignar_usuario) y ese usuario sale como autor.
--    Desde ahora, un CHECK impide guardar un dato sin usuario ni lote.
--
-- 2) INFORMES MENSUALES. El informe ejecutivo que entregaba MVM Consultora (texto + indicadores en USD MEP)
--    queda guardado por mes, con su autor. Se carga el de Octubre 2026 (último entregado) y el estudio
--    sigue cargando los próximos desde el panel (informe_guardar).

BEGIN;

-- ===================== 1) lotes de carga =====================
CREATE TABLE IF NOT EXISTS lotes_carga (
  id serial PRIMARY KEY,
  tipo text NOT NULL DEFAULT 'migracion' CHECK (tipo IN ('migracion','importacion','informe')),
  descripcion text NOT NULL,             -- qué se cargó
  responsable text NOT NULL,             -- cómo se muestra mientras no se identifique al usuario
  fuente_original text,                  -- de dónde salió el dato
  usuario_id int REFERENCES usuarios(id),-- quién lo cargó, cuando se identifica
  identificado_por int REFERENCES usuarios(id),
  identificado_en timestamptz,
  creado_en timestamptz NOT NULL DEFAULT now()
);

INSERT INTO lotes_carga(id, tipo, descripcion, responsable, fuente_original, creado_en) VALUES
 (1, 'migracion',
  'Migración inicial: datos de cómo se llevaba el negocio antes del panel (movimientos de cajas, cash flow semanal, conceptos mensuales, presupuesto, cobertura de fuentes e IPC)',
  'Migración de datos (planillas anteriores)',
  'Planillas de cajas importadas (Caja Playa 1, Caja Playa 2, Caja Refishop), extracto bancario y tablero Power BI de MVM Consultora',
  '2026-12-08 12:50:00+00'),
 (2, 'informe',
  'Informe Ejecutivo Octubre 2026 de MVM Consultora, cargado tal como lo entregaron',
  'MVM Consultora (Lic. Mercedes Molina Vasvari · Ing. Luisa Matorras)',
  'EL_PORTAL_DE_CAFAYATE_Informe_OCTUBRE_2026.pdf', now())
ON CONFLICT (id) DO NOTHING;
SELECT setval('lotes_carga_id_seq', greatest((SELECT max(id) FROM lotes_carga), 1));

-- ===================== columnas de autoría =====================
ALTER TABLE movimientos         ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
ALTER TABLE ipc_mensual         ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
ALTER TABLE posicion_corto_plazo ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
ALTER TABLE ventas_volumen      ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['cashflow_semanal','conceptos_mensuales','presupuesto','cobertura_fuentes'] LOOP
    EXECUTE format('ALTER TABLE %I ADD COLUMN IF NOT EXISTS cargado_por int REFERENCES usuarios(id)', t);
    EXECUTE format('ALTER TABLE %I ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id)', t);
    EXECUTE format('ALTER TABLE %I ADD COLUMN IF NOT EXISTS cargado_en timestamptz NOT NULL DEFAULT now()', t);
  END LOOP;
END $$;

-- lo que hoy no tiene autor es de la migración
UPDATE movimientos SET lote_id = 1 WHERE cargado_por IS NULL AND lote_id IS NULL;
UPDATE movimientos SET origen = 'migracion' WHERE origen = 'importado' AND lote_id = 1;
ALTER TABLE movimientos ALTER COLUMN origen SET DEFAULT 'carga';
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['ipc_mensual','posicion_corto_plazo','ventas_volumen',
                           'cashflow_semanal','conceptos_mensuales','presupuesto','cobertura_fuentes'] LOOP
    EXECUTE format('UPDATE %I SET lote_id = 1 WHERE cargado_por IS NULL AND lote_id IS NULL', t);
  END LOOP;
  -- la fecha de carga de lo migrado es la de la migración (no la de hoy)
  FOREACH t IN ARRAY ARRAY['cashflow_semanal','conceptos_mensuales','presupuesto','cobertura_fuentes'] LOOP
    EXECUTE format('UPDATE %I SET cargado_en = %L WHERE lote_id = 1', t, '2026-12-08 12:50:00+00');
  END LOOP;
  -- de acá en adelante nadie guarda un dato sin autor
  FOREACH t IN ARRAY ARRAY['movimientos','ipc_mensual','posicion_corto_plazo','ventas_volumen',
                           'cashflow_semanal','conceptos_mensuales','presupuesto','cobertura_fuentes'] LOOP
    BEGIN
      EXECUTE format('ALTER TABLE %I ADD CONSTRAINT %I CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)', t, t || '_autor_chk');
    EXCEPTION WHEN duplicate_object THEN NULL; END;
  END LOOP;
END $$;
CREATE INDEX IF NOT EXISTS movimientos_lote_idx ON movimientos(lote_id) WHERE lote_id IS NOT NULL;

-- autor de un dato, listo para mostrar
--   tipo usuario   -> lo cargó un usuario del panel
--   tipo migracion -> vino de un lote; si el lote ya tiene usuario identificado, sale ese nombre
CREATE OR REPLACE FUNCTION autor_json(p_usuario int, p_lote int) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT CASE
    WHEN p_usuario IS NOT NULL THEN
      jsonb_build_object('tipo', 'usuario', 'usuario_id', p_usuario,
        'nombre', (SELECT nombre FROM usuarios WHERE id = p_usuario))
    WHEN p_lote IS NOT NULL THEN
      (SELECT jsonb_build_object('tipo', l.tipo, 'lote_id', l.id, 'usuario_id', l.usuario_id,
         'nombre', coalesce(u.nombre, l.responsable),
         'detalle', CASE WHEN u.id IS NOT NULL THEN l.responsable ELSE l.fuente_original END,
         'identificado', u.id IS NOT NULL)
       FROM lotes_carga l LEFT JOIN usuarios u ON u.id = l.usuario_id WHERE l.id = p_lote)
    ELSE jsonb_build_object('tipo', 'sin_dato', 'nombre', 'Sin autor registrado')
  END
$f$;

-- movimiento -> json: agrega lote y autor (cargado_por_nombre queda con el autor a mostrar)
CREATE OR REPLACE FUNCTION mov_json(m movimientos) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT jsonb_build_object('id', m.id, 'fecha', m.fecha, 'concepto', m.concepto, 'importe', m.importe,
    'imputacion', m.imputacion, 'categoria', m.categoria, 'concepto_id', m.concepto_id,
    'fuente_id', m.fuente_id, 'fuente', (SELECT nombre FROM fuentes WHERE id = m.fuente_id),
    'medio_pago', m.medio_pago, 'turno', m.turno, 'comprobante', m.comprobante, 'observacion', m.observacion,
    'periodo', to_char(m.periodo, 'YYYY-MM'), 'origen', m.origen, 'estado', m.estado, 'alertas', m.alertas,
    'creado_en', m.creado_en, 'cargado_por', m.cargado_por, 'lote_id', m.lote_id,
    'autor', autor_json(m.cargado_por, m.lote_id),
    'cargado_por_nombre', autor_json(m.cargado_por, m.lote_id)->>'nombre',
    'revisado_por_nombre', (SELECT nombre FROM usuarios WHERE id = m.revisado_por), 'revisado_en', m.revisado_en,
    'nota_revision', m.nota_revision,
    'tipo', c.tipo, 'comportamiento', c.comportamiento, 'naturaleza', c.naturaleza, 'centro', c.centro, 'frecuencia', c.frecuencia)
  FROM (SELECT 1) x LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
$f$;

-- ===================== 2) informes mensuales =====================
CREATE TABLE IF NOT EXISTS informes_mensuales (
  id serial PRIMARY KEY,
  anio int NOT NULL,
  mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  emisor text NOT NULL DEFAULT 'CPN²',            -- quién firma el informe: MVM Consultora (hasta oct-2026), CPN² desde ahí
  titulo text NOT NULL,
  firmantes text,
  moneda text NOT NULL DEFAULT 'USD MEP',         -- en qué está expresado (MVM medía en dólar MEP)
  resumen text,
  secciones jsonb NOT NULL DEFAULT '[]',          -- [{titulo, texto}]
  link_tablero text,                              -- tablero Power BI de la consultora
  estado text NOT NULL DEFAULT 'publicado' CHECK (estado IN ('borrador','publicado')),
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  actualizado_en timestamptz NOT NULL DEFAULT now(),
  UNIQUE (anio, mes, emisor),
  CONSTRAINT informes_mensuales_autor_chk CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS informe_indicadores (
  informe_id int NOT NULL REFERENCES informes_mensuales(id) ON DELETE CASCADE,
  clave text NOT NULL,
  etiqueta text NOT NULL,
  grupo text NOT NULL DEFAULT 'resultado',        -- resultado / financiero / impositivo / evolutivo / estructura
  valor numeric(16,2),
  unidad text NOT NULL CHECK (unidad IN ('USD','%','USD/m3','ARS','m3')),
  referencia numeric(16,2),                       -- valor contra el que se compara
  referencia_etiqueta text,                       -- "mes anterior", "Ene-Oct 2025"...
  nota text,
  orden int NOT NULL DEFAULT 100,
  PRIMARY KEY (informe_id, clave)
);

-- resumen de autoría de un mes: quién cargó cada parte del tablero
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
     WHERE anio = p_anio AND mes = p_mes GROUP BY 2, 3)
  SELECT coalesce(jsonb_agg(jsonb_build_object('dato', dato, 'n', n, 'ultima', ultima,
           'autor', autor_json(cargado_por, lote_id)) ORDER BY dato, n DESC), '[]') FROM x
$f$;

-- Informe Octubre 2026 (MVM Consultora). Textos y cifras tal cual el PDF entregado.
INSERT INTO informes_mensuales(anio, mes, emisor, titulo, firmantes, moneda, resumen, secciones, link_tablero, lote_id, creado_en, actualizado_en)
VALUES (2026, 10, 'MVM Consultora', 'Informe Ejecutivo – EL PORTAL DE CAFAYATE · Octubre 2026',
 'Lic. Mercedes Molina Vasvari · Ing. Luisa Matorras', 'USD MEP',
 'Octubre cerró con pérdida después de impuestos de USD 11.150 (rentabilidad mensual -4,49 %). El acumulado Ene-Oct sigue positivo: USD 57.830 (2,48 %). Considerando la inversión del mes, el beneficio final fue -USD 12.130 (-4,89 %).',
 $j$[
  {"titulo": "Resultado", "texto": "Durante el mes de Octubre el negocio alcanzó una rentabilidad negativa después de impuestos, con una pérdida mensual de USD 11.150 y una rentabilidad del (4,49 %) mensual negativa. El Beneficio Neto acumulado Ene-Oct 2026 se mantiene positivo, alcanzando los USD 57.830 con una Rentabilidad Acumulada de 2,48 % (después de impuestos). Considerando lo invertido en el proyecto, el beneficio final mensual fue negativo de USD 12.130 en Octubre, lo que representa una Rentabilidad Final MENSUAL de (4,89 %) negativa. La inversión acumulada de la obra desde enero es USD 94.300, lo que representa el 4,05 % de los Ingresos totales incluyendo los USD 30.534 aportados por los socios."},
  {"titulo": "Aspectos económico-financieros", "texto": "El impacto combinado de \"Acuerdo CC + Cuotas de Préstamo Bancario y No Bancario\" sobre los ingresos fue del 3,08 %, correspondiendo casi en su totalidad a \"Cuotas Préstamo\" dado que el impacto del Acuerdo CC fue de 0,00 %. Este impacto es mayor al del mes anterior que fue del 1,45 %, aunque cabe aclarar que no se habían pagado cuotas de préstamos NO bancarios y en Octubre se regularizó la situación. Durante Octubre se solicitó un nuevo préstamo NO bancario de USD 22.241. También se realizó una devolución a socio de USD 8.134."},
  {"titulo": "Aspectos impositivos", "texto": "NO se registraron débitos de Impuesto sobre los Ingresos Brutos SIRCREB (Salta). En Tucumán, en cambio, los débitos se mantuvieron regulares y sin variaciones significativas. A partir de Enero se agrega el pago de una deuda antigua de Rentas Tucumán en cuotas de 800 USD mensuales aproximadamente; la misma ya fue cancelada en el mes de JULIO. Las comisiones de medios virtuales de pago (tarjetas, billeteras virtuales) mostraron un leve descenso respecto al mes anterior, representando el 7,84 % de los impuestos abonados. El descenso porcentual parece muy importante, pero es consecuencia de haber impactado este mes fuertemente el Plan de Pagos de AFIP. Se recomienda un análisis de impacto de las comisiones de Mercado Pago vs Payway en base a información más detallada a ser solicitada a ambos prestadores."},
  {"titulo": "Análisis evolutivo 2026 vs 2025", "texto": "Indicador U$D/m3: cuántos dólares de ganancia antes de impuestos quedan por cada m3 vendido. En Ene-Oct 2026 se obtuvieron U$D 63 por m3, frente a U$D 45 por m3 en 2025. El Beneficio antes de Impuestos (valores constantes, dólar MEP) del acumulado Ene-Oct 2026 resultó U$D 89.000, contra U$D 60.000 en el mismo período de 2025. La tendencia de cierre de la Rentabilidad antes de Impuestos 2026 (medida en agosto) es de -0,04 %, mientras que el año pasado, medida en agosto también, fue de 1,61 %. De mantenerse las condiciones actuales, el cierre 2026 sería muy cercano al punto de equilibrio."},
  {"titulo": "Proporción de cada gasto vs ingreso (Tablero hoja 7)", "texto": "En Octubre se destacan: Compra de Combustibles 85,42 %, Salarios 4,03 %, Cuota Préstamo 3,08 %, Impuestos 1,70 %. Todo el análisis es desde el punto de vista económico. Desde Agosto ya no se utiliza el camión propio: se contrató flete a Servicio San Roque."},
  {"titulo": "Conclusión final", "texto": "El negocio presenta un desempeño económico sólido. La eficiencia operativa se mantiene estable respecto del 2025. La estructura financiera muestra un endeudamiento controlado, aunque se recomienda mantener mucho foco de atención en el mismo para evitar perder ese control. La carga impositiva continúa siendo un factor relevante en el resultado. Este análisis se complementará con el Informe de Análisis Financiero."}
 ]$j$::jsonb,
 NULL  -- el link del tablero no va en el repo: se carga en la base,
 2, now(), now())
ON CONFLICT (anio, mes, emisor) DO NOTHING;

INSERT INTO informe_indicadores(informe_id, clave, etiqueta, grupo, valor, unidad, referencia, referencia_etiqueta, nota, orden)
SELECT i.id, v.clave, v.etiqueta, v.grupo, v.valor, v.unidad, v.referencia, v.ref_et, v.nota, v.orden
FROM informes_mensuales i, (VALUES
  ('beneficio_neto_mes',       'Beneficio neto del mes (después de impuestos)', 'resultado', -11150, 'USD', NULL::numeric, NULL, NULL, 10),
  ('rentabilidad_mes',         'Rentabilidad mensual después de impuestos',      'resultado',  -4.49, '%',   NULL, NULL, NULL, 11),
  ('beneficio_neto_acum',      'Beneficio neto acumulado Ene-Oct',               'resultado',  57830, 'USD', NULL, NULL, NULL, 12),
  ('rentabilidad_acum',        'Rentabilidad acumulada después de impuestos',    'resultado',   2.48, '%',   NULL, NULL, NULL, 13),
  ('beneficio_final_mes',      'Beneficio final del mes (con inversión)',        'resultado', -12130, 'USD', NULL, NULL, NULL, 14),
  ('rentabilidad_final_mes',   'Rentabilidad final mensual (con inversión)',     'resultado',  -4.89, '%',   NULL, NULL, NULL, 15),
  ('inversion_acum',           'Inversión acumulada de la obra desde enero',     'resultado',  94300, 'USD', NULL, NULL, NULL, 16),
  ('inversion_sobre_ingresos', 'Inversión acumulada sobre ingresos totales',     'resultado',   4.05, '%',   NULL, NULL, 'Ingresos incluyen aportes de socios', 17),
  ('aportes_socios_acum',      'Aportes de socios incluidos en ingresos',        'resultado',  30534, 'USD', NULL, NULL, NULL, 18),
  ('impacto_financiero',       'Acuerdo CC + cuotas de préstamos sobre ingresos','financiero',  3.08, '%',   1.45, 'Mes anterior', 'En septiembre no se pagaron cuotas no bancarias', 20),
  ('impacto_acuerdo_cc',       'Acuerdo CC sobre ingresos',                      'financiero',  0.00, '%',   NULL, NULL, NULL, 21),
  ('prestamo_no_bancario_recibido','Nuevo préstamo NO bancario',                 'financiero', 22241, 'USD', NULL, NULL, NULL, 22),
  ('devolucion_socio',         'Devolución a socio',                             'financiero',  8134, 'USD', NULL, NULL, NULL, 23),
  ('comisiones_sobre_impuestos','Comisiones de medios virtuales sobre impuestos abonados','impositivo', 7.84, '%', NULL, NULL, 'Baja por el plan de pagos AFIP del mes', 30),
  ('iibb_sircreb',             'Débitos IIBB SIRCREB (Salta)',                   'impositivo',     0, 'USD', NULL, NULL, 'No se registraron débitos', 31),
  ('usd_por_m3_acum',          'Beneficio antes de impuestos por m3 (Ene-Oct)',  'evolutivo',     63, 'USD/m3', 45, 'Ene-Oct 2025', NULL, 40),
  ('beneficio_ai_acum',        'Beneficio antes de impuestos acumulado Ene-Oct', 'evolutivo',  89000, 'USD', 60000, 'Ene-Oct 2025', 'Valores constantes, dólar MEP', 41),
  ('tendencia_rentab_cierre',  'Tendencia de cierre de rentabilidad antes de impuestos', 'evolutivo', -0.04, '%', 1.61, 'Cierre 2025 (medido en agosto)', 'Medida en agosto', 42),
  ('part_combustibles',        'Compra de combustibles sobre ingresos',          'estructura', 85.42, '%',   NULL, NULL, NULL, 50),
  ('part_salarios',            'Salarios sobre ingresos',                        'estructura',  4.03, '%',   NULL, NULL, NULL, 51),
  ('part_cuota_prestamo',      'Cuota préstamo sobre ingresos',                  'estructura',  3.08, '%',   NULL, NULL, NULL, 52),
  ('part_impuestos',           'Impuestos sobre ingresos',                       'estructura',  1.70, '%',   NULL, NULL, NULL, 53)
) AS v(clave, etiqueta, grupo, valor, unidad, referencia, ref_et, nota, orden)
WHERE i.anio = 2026 AND i.mes = 10 AND i.emisor = 'MVM Consultora'
ON CONFLICT (informe_id, clave) DO NOTHING;

-- informe -> json con indicadores y autor
CREATE OR REPLACE FUNCTION informe_json(i informes_mensuales) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT to_jsonb(i) - 'cargado_por' - 'lote_id'
    || jsonb_build_object('autor', autor_json(i.cargado_por, i.lote_id),
         'indicadores', (SELECT coalesce(jsonb_agg(to_jsonb(k) - 'informe_id' ORDER BY k.orden, k.clave), '[]')
                         FROM informe_indicadores k WHERE k.informe_id = i.id))
$f$;

-- listar informes: ?anio&mes (sin mes: todos los del año; sin nada: los últimos 12). Ve quien ve reportes.
CREATE OR REPLACE FUNCTION informes_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_anio int; v_mes int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_reportes')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  BEGIN v_anio := nullif(p->>'anio', '')::int; v_mes := nullif(p->>'mes', '')::int;
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END;
  RETURN jsonb_build_object('ok', true, 'informes', (
    SELECT coalesce(jsonb_agg(informe_json(i) ORDER BY i.anio DESC, i.mes DESC, i.emisor), '[]') FROM (
      SELECT * FROM informes_mensuales
       WHERE (aud OR estado = 'publicado')
         AND (v_anio IS NULL OR anio = v_anio) AND (v_mes IS NULL OR mes = v_mes)
       ORDER BY anio DESC, mes DESC LIMIT CASE WHEN v_anio IS NULL THEN 12 ELSE 100 END) i),
    'autoria', CASE WHEN v_anio IS NOT NULL AND v_mes IS NOT NULL THEN autoria_mes(v_anio, v_mes) END);
END $f$;

-- alta/edición de un informe (auditor). El autor es siempre el usuario de la sesión.
-- {anio, mes, emisor?, titulo, firmantes?, moneda?, resumen?, secciones?:[{titulo,texto}], link_tablero?, estado?,
--  indicadores?:[{clave, etiqueta, grupo?, valor, unidad, referencia?, referencia_etiqueta?, nota?, orden?}]}
-- Si vienen indicadores, reemplazan a los anteriores del informe. No se editan los informes de MVM (otro emisor).
CREATE OR REPLACE FUNCTION informe_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_uid int; v_anio int; v_mes int; v_emisor text; v_id int; x jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_uid := (yo->>'id')::int;
  BEGIN v_anio := (p->>'anio')::int; v_mes := (p->>'mes')::int;
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END;
  IF v_anio IS NULL OR v_mes IS NULL OR v_anio NOT BETWEEN 2015 AND 2100 OR v_mes NOT BETWEEN 1 AND 12 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Revisá el año y el mes'); END IF;
  IF length(trim(coalesce(p->>'titulo', ''))) < 3 THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné un título'); END IF;
  v_emisor := coalesce(nullif(trim(left(p->>'emisor', 60)), ''), 'CPN²');
  IF EXISTS (SELECT 1 FROM informes_mensuales WHERE anio = v_anio AND mes = v_mes AND emisor = v_emisor AND lote_id IS NOT NULL AND cargado_por IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ese informe vino de la migración y no se edita: cargá uno nuevo con emisor CPN²'); END IF;
  IF p ? 'secciones' AND jsonb_typeof(p->'secciones') <> 'array' THEN RETURN jsonb_build_object('ok', false, 'error', 'Secciones inválidas'); END IF;

  BEGIN
    INSERT INTO informes_mensuales(anio, mes, emisor, titulo, firmantes, moneda, resumen, secciones, link_tablero, estado, cargado_por)
    VALUES (v_anio, v_mes, v_emisor, left(trim(p->>'titulo'), 200), left(p->>'firmantes', 200),
      coalesce(nullif(trim(left(p->>'moneda', 20)), ''), 'USD MEP'), left(p->>'resumen', 4000),
      coalesce(p->'secciones', '[]'), left(p->>'link_tablero', 1000), coalesce(nullif(p->>'estado', ''), 'borrador'), v_uid)
    ON CONFLICT (anio, mes, emisor) DO UPDATE SET titulo = EXCLUDED.titulo, firmantes = EXCLUDED.firmantes,
      moneda = EXCLUDED.moneda, resumen = EXCLUDED.resumen, secciones = EXCLUDED.secciones,
      link_tablero = EXCLUDED.link_tablero, estado = EXCLUDED.estado, cargado_por = v_uid, actualizado_en = now()
    RETURNING id INTO v_id;

    IF p ? 'indicadores' THEN
      DELETE FROM informe_indicadores WHERE informe_id = v_id;
      FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'indicadores', '[]')) LOOP
        INSERT INTO informe_indicadores(informe_id, clave, etiqueta, grupo, valor, unidad, referencia, referencia_etiqueta, nota, orden)
        VALUES (v_id, left(x->>'clave', 60), left(coalesce(x->>'etiqueta', x->>'clave'), 200), coalesce(nullif(x->>'grupo', ''), 'resultado'),
          nullif(x->>'valor', '')::numeric, x->>'unidad', nullif(x->>'referencia', '')::numeric,
          left(x->>'referencia_etiqueta', 100), left(x->>'nota', 300), coalesce((x->>'orden')::int, 100));
      END LOOP;
    END IF;
  EXCEPTION
    WHEN check_violation OR not_null_violation OR invalid_text_representation OR numeric_value_out_of_range OR unique_violation THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Revisá los datos del informe (indicadores: clave, valor y unidad USD, %, USD/m3, ARS o m3)');
  END;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES (v_uid, 'informe_guardar', jsonb_build_object('id', v_id, 'anio', v_anio, 'mes', v_mes, 'emisor', v_emisor));
  RETURN jsonb_build_object('ok', true, 'informe', (SELECT informe_json(i) FROM informes_mensuales i WHERE i.id = v_id));
END $f$;

-- lotes: listar (auditor) y asignar el usuario que hizo la carga, cuando se identifica
CREATE OR REPLACE FUNCTION lotes_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true, 'lotes', (SELECT coalesce(jsonb_agg(to_jsonb(l)
      || jsonb_build_object('autor', autor_json(NULL, l.id),
           'movimientos', (SELECT count(*) FROM movimientos WHERE lote_id = l.id),
           'cashflow_semanal', (SELECT count(*) FROM cashflow_semanal WHERE lote_id = l.id),
           'conceptos_mensuales', (SELECT count(*) FROM conceptos_mensuales WHERE lote_id = l.id),
           'presupuesto', (SELECT count(*) FROM presupuesto WHERE lote_id = l.id),
           'cobertura_fuentes', (SELECT count(*) FROM cobertura_fuentes WHERE lote_id = l.id),
           'ipc', (SELECT count(*) FROM ipc_mensual WHERE lote_id = l.id),
           'informes', (SELECT count(*) FROM informes_mensuales WHERE lote_id = l.id))
      ORDER BY l.id), '[]') FROM lotes_carga l));
END $f$;

-- {lote_id, usuario_id}: usuario_id null/vacío vuelve a "sin identificar"
CREATE OR REPLACE FUNCTION lote_asignar_usuario(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_lote int; v_usr int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_lote := (p->>'lote_id')::int; v_usr := nullif(p->>'usuario_id', '')::int;
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Datos inválidos'); END;
  IF NOT EXISTS (SELECT 1 FROM lotes_carga WHERE id = v_lote) THEN RETURN jsonb_build_object('ok', false, 'error', 'No existe el lote'); END IF;
  IF v_usr IS NOT NULL AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_usr) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'No existe el usuario'); END IF;
  UPDATE lotes_carga SET usuario_id = v_usr, identificado_por = (yo->>'id')::int, identificado_en = now() WHERE id = v_lote;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'lote_asignar_usuario', jsonb_build_object('lote_id', v_lote, 'usuario_id', v_usr));
  RETURN jsonb_build_object('ok', true, 'autor', autor_json(NULL, v_lote));
END $f$;

-- ===================== tablero: autoría y último informe en api_datos =====================
CREATE OR REPLACE FUNCTION public.api_datos(p_anio integer DEFAULT 2026, p_mes integer DEFAULT 9)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'cf', (SELECT coalesce(jsonb_agg(jsonb_build_object('c', concepto, 't', total, 'w', to_jsonb(semanas), 'f', coalesce(origen,'')) ORDER BY orden), '[]')
           FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1)),
    'ppto', (SELECT coalesce(jsonb_object_agg(tipo, v), '{}') FROM
              (SELECT tipo, jsonb_agg(importe ORDER BY mes) v FROM presupuesto WHERE anio = p_anio GROUP BY tipo) x),
    'cat', (SELECT coalesce(jsonb_object_agg(concepto, v), '{}') FROM
              (SELECT concepto, jsonb_agg(importe ORDER BY mes) v FROM conceptos_mensuales WHERE anio = p_anio GROUP BY concepto) x),
    'src', (SELECT coalesce(jsonb_object_agg(mes::text, v), '{}') FROM
              (SELECT mes, jsonb_object_agg(fuente, valor) v FROM cobertura_fuentes WHERE anio = p_anio GROUP BY mes) x),
    'mov', (SELECT coalesce(jsonb_agg(jsonb_build_object('d', to_char(m.fecha,'DD/MM'), 'c', m.concepto, 'i', m.importe,
              'imp', m.imputacion, 'cat', m.categoria, 'src', f.nombre, 'e', m.estado,
              'a', autor_json(m.cargado_por, m.lote_id)->>'nombre') ORDER BY m.id), '[]')
            FROM movimientos m LEFT JOIN fuentes f ON f.id = m.fuente_id
            WHERE extract(year FROM m.fecha) = p_anio AND extract(month FROM m.fecha) = p_mes AND m.estado <> 'anulado'),
    'autoria', autoria_mes(p_anio, p_mes),
    -- último informe publicado hasta el mes pedido (para el asistente y el panel)
    'informe', (SELECT informe_json(i) FROM informes_mensuales i
                WHERE i.estado = 'publicado' AND (i.anio, i.mes) <= (p_anio, p_mes)
                ORDER BY i.anio DESC, i.mes DESC, i.actualizado_en DESC LIMIT 1)
  );
$function$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION autor_json(int, int), autoria_mes(int, int), informe_json(informes_mensuales),
  informes_listar(text, jsonb), informe_guardar(text, jsonb), lotes_listar(text, jsonb), lote_asignar_usuario(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION informes_listar(text, jsonb), informe_guardar(text, jsonb),
  lotes_listar(text, jsonb), lote_asignar_usuario(text, jsonb) TO portal_api;

COMMIT;
