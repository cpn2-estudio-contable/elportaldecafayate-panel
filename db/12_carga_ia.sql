-- CPN² · El Portal de Cafayate · Carga asistida por IA (operarios)
--   1. Cierre de turno por PDF: la IA lee el PDF, el operario confirma o edita. De ahí salen:
--      litros vendidos (se restan del stock), cobros por medio (efectivo, tarjetas, QR, transferencias, remitos),
--      gastos pagados con la caja del turno y la diferencia de caja.
--   2. Bancos (Nación y Macro) por Excel: la IA reconoce las columnas y clasifica cada tipo de movimiento;
--      se guardan SOLO totales por día y por grupo (no cada operación, ni el Excel).
--   3. Seguimiento: lo vendido con tarjeta / transferencia en los cierres contra lo acreditado en los bancos (prueba global).
--   4. Pendientes del operario: qué cierres y extractos faltan cada día (lo usa el asistente de carga).
-- Migración aditiva. Se corre como portal_owner después de 11_fuentes_importadas.sql.
-- Los archivos NO se guardan: sólo su huella (sha-256) para no cargar dos veces el mismo y lo que leyó la IA.

BEGIN;

-- ===================== parámetros nuevos (los ajusta el auditor) =====================
INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('bancos_carga', '[{"codigo":"nacion","nombre":"Banco Nación"},{"codigo":"macro","nombre":"Banco Macro"}]',
     'Bancos cuyos extractos diarios (Excel) se suben en el panel de carga'),
  ('plazos_acreditacion', '{"Tarjeta de débito":2,"Tarjeta de crédito":10,"QR / Mercado Pago":1,"Transferencia":0}',
     'Días hábiles que tarda en acreditarse cada medio de cobro (para el seguimiento de cobros)'),
  ('tolerancia_caja', '500', 'Diferencia de caja (en $) que se considera normal en un cierre de turno'),
  ('dias_control_carga', '14', 'Días para atrás que controla el asistente de carga (qué falta cargar)'),
  ('inicio_carga_ia', to_jsonb(to_char((now() AT TIME ZONE 'America/Argentina/Salta')::date, 'YYYY-MM-DD')),
     'Desde qué fecha se exige cargar cierres y extractos (los días anteriores no figuran como faltantes)')
ON CONFLICT (clave) DO NOTHING;

-- ===================== productos (combustibles) y stock =====================
CREATE TABLE IF NOT EXISTS productos_combustible (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,                 -- como lo ve el operario
  alias text[] NOT NULL DEFAULT '{}',          -- cómo puede aparecer en el PDF (la IA lo usa para reconocerlo)
  capacidad_litros numeric(12,2),              -- capacidad de tanque(s), para el % de stock
  stock_minimo numeric(12,2),                  -- debajo de esto se avisa
  orden int NOT NULL DEFAULT 100,
  activo boolean NOT NULL DEFAULT true
);
INSERT INTO productos_combustible(nombre, alias, orden) VALUES
  ('Nafta Súper',    '{SUPER,"NAFTA SUPER",NS}', 10),
  ('Nafta Premium',  '{PREMIUM,"NAFTA PREMIUM",INFINIA,"V-POWER NAFTA"}', 20),
  ('Gasoil',         '{DIESEL,GASOIL,"GAS OIL","DIESEL 500","GASOIL GRADO 2"}', 30),
  ('Gasoil Premium', '{"DIESEL PREMIUM","GASOIL PREMIUM","INFINIA DIESEL","GRADO 3"}', 40)
ON CONFLICT (nombre) DO NOTHING;

-- ===================== lecturas de la IA (sin archivo: sólo huella y resultado) =====================
CREATE TABLE IF NOT EXISTS ia_lecturas (
  id bigserial PRIMARY KEY,
  tipo text NOT NULL CHECK (tipo IN ('cierre_pdf','banco_excel')),
  archivo_nombre text,
  archivo_hash text NOT NULL,                  -- sha-256 del PDF / de las filas del Excel
  valido boolean NOT NULL,                     -- ¿la IA reconoció el documento correcto?
  motivo text,
  resultado jsonb,                             -- lo que leyó la IA (para comparar con lo confirmado)
  uso jsonb,                                   -- tokens
  usuario_id int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  confirmado_en timestamptz
);
CREATE INDEX IF NOT EXISTS ia_lecturas_hash_idx ON ia_lecturas(archivo_hash);

-- ===================== cierres de turno =====================
CREATE TABLE IF NOT EXISTS cierres_turno (
  id bigserial PRIMARY KEY,
  fecha date NOT NULL,
  turno text NOT NULL,                          -- uno de parametros_carga.turnos
  responsable text,                             -- playero / encargado que figura en el PDF
  numero_cierre text,
  hora_apertura text, hora_cierre text,
  total_ventas numeric(16,2),
  total_cobros numeric(16,2),
  total_gastos numeric(16,2),
  efectivo_esperado numeric(16,2),
  efectivo_declarado numeric(16,2),             -- lo que rindió el turno
  diferencia_caja numeric(16,2),                -- declarado - esperado (negativo = faltante)
  observacion text,
  lectura_id bigint REFERENCES ia_lecturas(id),
  archivo_hash text,
  editado boolean NOT NULL DEFAULT false,       -- el operario cambió algo de lo que leyó la IA
  cambios jsonb,                                -- qué cambió
  estado text NOT NULL DEFAULT 'confirmado' CHECK (estado IN ('confirmado','observado','anulado')),
  motivo_anulacion text,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  anulado_por int REFERENCES usuarios(id), anulado_en timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS cierres_turno_unico ON cierres_turno(fecha, turno) WHERE estado <> 'anulado';
CREATE UNIQUE INDEX IF NOT EXISTS cierres_turno_hash ON cierres_turno(archivo_hash) WHERE estado <> 'anulado' AND archivo_hash IS NOT NULL;

CREATE TABLE IF NOT EXISTS cierre_combustible (
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  producto_id int NOT NULL REFERENCES productos_combustible(id),
  litros numeric(12,2) NOT NULL CHECK (litros >= 0),
  precio numeric(12,2),
  importe numeric(16,2),
  PRIMARY KEY (cierre_id, producto_id)
);
CREATE TABLE IF NOT EXISTS cierre_cobros (
  id bigserial PRIMARY KEY,
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  medio text NOT NULL,                          -- uno de parametros_carga.medios_pago
  detalle text,                                 -- marca de tarjeta, lote, cliente del remito...
  cupones int,
  importe numeric(16,2) NOT NULL
);
CREATE TABLE IF NOT EXISTS cierre_gastos (
  id bigserial PRIMARY KEY,
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  concepto text NOT NULL,
  comprobante text,
  importe numeric(16,2) NOT NULL CHECK (importe >= 0)
);
CREATE TABLE IF NOT EXISTS cierre_otros_ingresos (     -- tienda, lubricantes, etc. que se rinden en el turno
  id bigserial PRIMARY KEY,
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL
);

-- stock: ventas (salen solas de los cierres), compras (remitos de Refinor), mediciones de tanque y ajustes
CREATE TABLE IF NOT EXISTS stock_movimientos (
  id bigserial PRIMARY KEY,
  producto_id int NOT NULL REFERENCES productos_combustible(id),
  fecha date NOT NULL,
  tipo text NOT NULL CHECK (tipo IN ('venta','compra','medicion','ajuste')),
  litros numeric(12,2) NOT NULL,                -- venta: negativo; compra: positivo; medicion: litros medidos en tanque
  cierre_id bigint REFERENCES cierres_turno(id) ON DELETE CASCADE,
  comprobante text,
  observacion text,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS stock_mov_prod_fecha ON stock_movimientos(producto_id, fecha);

-- ===================== bancos: totales por día y por grupo =====================
CREATE TABLE IF NOT EXISTS banco_dias (
  id bigserial PRIMARY KEY,
  banco text NOT NULL,                          -- codigo de parametros_carga.bancos_carga
  cuenta text NOT NULL DEFAULT 'principal',
  fecha date NOT NULL,
  saldo_inicial numeric(16,2),
  saldo_final numeric(16,2),
  creditos numeric(16,2) NOT NULL DEFAULT 0,
  debitos numeric(16,2) NOT NULL DEFAULT 0,
  movimientos int NOT NULL DEFAULT 0,
  lectura_id bigint REFERENCES ia_lecturas(id),
  archivo_hash text,
  editado boolean NOT NULL DEFAULT false,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  UNIQUE (banco, cuenta, fecha)
);
CREATE TABLE IF NOT EXISTS banco_grupos (
  dia_id bigint NOT NULL REFERENCES banco_dias(id) ON DELETE CASCADE,
  grupo text NOT NULL CHECK (grupo IN ('tarjetas','qr_billeteras','transferencias_recibidas','depositos_efectivo',
     'transferencias_enviadas','pago_combustible','sueldos','impuestos','comisiones_gastos','prestamos',
     'debitos_automaticos','cheques','otros_creditos','otros_debitos')),
  subgrupo text NOT NULL DEFAULT '',            -- marca de tarjeta, impuesto, banco/billetera...
  creditos numeric(16,2) NOT NULL DEFAULT 0,
  debitos numeric(16,2) NOT NULL DEFAULT 0,
  cantidad int NOT NULL DEFAULT 0,
  PRIMARY KEY (dia_id, grupo, subgrupo)
);

-- ===================== utilidades =====================
CREATE OR REPLACE FUNCTION ia_num(v jsonb) RETURNS numeric LANGUAGE plpgsql IMMUTABLE
AS $f$ BEGIN
  IF v IS NULL OR jsonb_typeof(v) = 'null' THEN RETURN NULL; END IF;
  RETURN round((v #>> '{}')::numeric, 2);
EXCEPTION WHEN others THEN RETURN NULL; END $f$;

CREATE OR REPLACE FUNCTION cierre_json(c cierres_turno, p_detalle boolean DEFAULT true) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT to_jsonb(c) - 'cambios' || jsonb_build_object(
    'cargado_por_nombre', (SELECT nombre FROM usuarios WHERE id = c.cargado_por),
    'litros', (SELECT coalesce(sum(litros), 0) FROM cierre_combustible WHERE cierre_id = c.id))
  || CASE WHEN p_detalle THEN jsonb_build_object('cambios', c.cambios,
    'combustibles', (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', x.producto_id, 'producto', p.nombre,
        'litros', x.litros, 'precio', x.precio, 'importe', x.importe) ORDER BY p.orden), '[]')
      FROM cierre_combustible x JOIN productos_combustible p ON p.id = x.producto_id WHERE x.cierre_id = c.id),
    'cobros', (SELECT coalesce(jsonb_agg(jsonb_build_object('medio', medio, 'detalle', detalle, 'cupones', cupones, 'importe', importe) ORDER BY id), '[]')
      FROM cierre_cobros WHERE cierre_id = c.id),
    'gastos', (SELECT coalesce(jsonb_agg(jsonb_build_object('concepto', concepto, 'comprobante', comprobante, 'importe', importe) ORDER BY id), '[]')
      FROM cierre_gastos WHERE cierre_id = c.id),
    'otros_ingresos', (SELECT coalesce(jsonb_agg(jsonb_build_object('concepto', concepto, 'importe', importe) ORDER BY id), '[]')
      FROM cierre_otros_ingresos WHERE cierre_id = c.id)) ELSE '{}'::jsonb END
$f$;

-- stock teórico por producto: última medición + compras + ventas + ajustes posteriores
CREATE OR REPLACE FUNCTION stock_estado_json() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH ult AS (
    SELECT DISTINCT ON (producto_id) producto_id, fecha, litros, id FROM stock_movimientos
     WHERE tipo = 'medicion' ORDER BY producto_id, fecha DESC, id DESC)
  SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', p.id, 'producto', p.nombre,
      'capacidad', p.capacidad_litros, 'minimo', p.stock_minimo,
      'medicion_fecha', u.fecha, 'medicion_litros', u.litros,
      'compras', coalesce(s.compras, 0), 'ventas', coalesce(s.ventas, 0), 'ajustes', coalesce(s.ajustes, 0),
      'teorico', CASE WHEN u.id IS NULL THEN NULL ELSE u.litros + coalesce(s.compras, 0) + coalesce(s.ventas, 0) + coalesce(s.ajustes, 0) END,
      'ventas_7d', (SELECT coalesce(-sum(litros), 0) FROM stock_movimientos v WHERE v.producto_id = p.id AND v.tipo = 'venta' AND v.fecha > hoy_ar() - 7)
    ) ORDER BY p.orden), '[]')
  FROM productos_combustible p
  LEFT JOIN ult u ON u.producto_id = p.id
  LEFT JOIN LATERAL (SELECT sum(litros) FILTER (WHERE tipo = 'compra') compras, sum(litros) FILTER (WHERE tipo = 'venta') ventas,
      sum(litros) FILTER (WHERE tipo = 'ajuste') ajustes
    FROM stock_movimientos m WHERE m.producto_id = p.id AND (u.id IS NULL OR m.fecha > u.fecha OR (m.fecha = u.fecha AND m.id > u.id))
      AND m.tipo <> 'medicion') s ON true
  WHERE p.activo
$f$;

-- qué falta cargar: cierres por turno y extractos de cada banco (días hábiles) de los últimos N días
CREATE OR REPLACE FUNCTION carga_pendientes_json(p_dias int DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH d AS (SELECT f::date AS fecha FROM generate_series(greatest(hoy_ar() - coalesce(p_dias, (param('dias_control_carga'))::text::int, 14),
                coalesce((param('inicio_carga_ia') #>> '{}')::date, hoy_ar() - 14)), hoy_ar(), '1 day') f),
  t AS (SELECT value #>> '{}' AS turno, ordinality AS n FROM jsonb_array_elements(param('turnos')) WITH ORDINALITY),
  b AS (SELECT value->>'codigo' AS banco, value->>'nombre' AS nombre FROM jsonb_array_elements(param('bancos_carga'))),
  dias AS (
    SELECT d.fecha, extract(isodow FROM d.fecha)::int AS dow,
      (SELECT jsonb_agg(jsonb_build_object('turno', t.turno, 'cargado',
          EXISTS (SELECT 1 FROM cierres_turno c WHERE c.fecha = d.fecha AND c.turno = t.turno AND c.estado <> 'anulado')) ORDER BY t.n) FROM t) AS turnos,
      (SELECT jsonb_agg(jsonb_build_object('banco', b.banco, 'nombre', b.nombre,
          'habil', extract(isodow FROM d.fecha) < 6,
          'cargado', EXISTS (SELECT 1 FROM banco_dias x WHERE x.fecha = d.fecha AND x.banco = b.banco))) FROM b) AS bancos
    FROM d)
  SELECT jsonb_build_object(
    'hoy', hoy_ar(),
    'dias', (SELECT jsonb_agg(jsonb_build_object('fecha', fecha, 'dow', dow, 'turnos', turnos, 'bancos', bancos) ORDER BY fecha DESC) FROM dias),
    -- el día de hoy no se cuenta como faltante (el turno puede estar abierto y el banco publica el extracto al día siguiente)
    'faltan_cierres', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', fecha, 'turno', x->>'turno') ORDER BY fecha), '[]')
        FROM dias, jsonb_array_elements(turnos) x WHERE NOT (x->>'cargado')::boolean AND fecha < hoy_ar()),
    'faltan_bancos', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', fecha, 'banco', x->>'banco', 'nombre', x->>'nombre') ORDER BY fecha), '[]')
        FROM dias, jsonb_array_elements(bancos) x WHERE NOT (x->>'cargado')::boolean AND (x->>'habil')::boolean AND fecha < hoy_ar()))
$f$;

-- ===================== API: datos para armar el panel =====================
CREATE OR REPLACE FUNCTION cargaia_inicio(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true, 'usuario', yo, 'hoy', hoy_ar(), 'auditor', (yo->>'puede_ver_auditoria')::boolean,
    'turnos', param('turnos'), 'medios_pago', param('medios_pago'), 'bancos', param('bancos_carga'),
    'plazos', param('plazos_acreditacion'), 'tolerancia_caja', param('tolerancia_caja'),
    'dias_retroactivos', param('dias_retroactivos'),
    'productos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'alias', alias) ORDER BY orden), '[]')
                  FROM productos_combustible WHERE activo),
    'grupos_banco', '["tarjetas","qr_billeteras","transferencias_recibidas","depositos_efectivo","transferencias_enviadas","pago_combustible","sueldos","impuestos","comisiones_gastos","prestamos","debitos_automaticos","cheques","otros_creditos","otros_debitos"]'::jsonb,
    'pendientes', carga_pendientes_json(),
    'stock', stock_estado_json(),
    'ultimos_cierres', (SELECT coalesce(jsonb_agg(cierre_json(c, false) ORDER BY c.fecha DESC, c.turno DESC), '[]')
       FROM (SELECT * FROM cierres_turno WHERE estado <> 'anulado' ORDER BY fecha DESC, id DESC LIMIT 10) c),
    'ultimos_bancos', (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.fecha DESC, x.banco), '[]')
       FROM (SELECT id, banco, cuenta, fecha, saldo_inicial, saldo_final, creditos, debitos, movimientos FROM banco_dias ORDER BY fecha DESC, id DESC LIMIT 10) x));
END $f$;

CREATE OR REPLACE FUNCTION operario_pendientes(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true) || carga_pendientes_json(least(greatest(coalesce((p->>'dias')::int, 14), 1), 62));
END $f$;

-- ===================== lecturas: antes de llamar a la IA y después =====================
-- previa: ¿este archivo ya se cargó? (si sí, no se gasta IA)
CREATE OR REPLACE FUNCTION ia_lectura_previa(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_hash text := p->>'hash'; r jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF p->>'tipo' = 'cierre_pdf' THEN
    SELECT jsonb_build_object('fecha', c.fecha, 'turno', c.turno, 'id', c.id, 'por', u.nombre) INTO r
      FROM cierres_turno c JOIN usuarios u ON u.id = c.cargado_por WHERE c.archivo_hash = v_hash AND c.estado <> 'anulado' LIMIT 1;
  ELSE
    SELECT jsonb_build_object('fecha', min(d.fecha), 'hasta', max(d.fecha), 'banco', min(d.banco), 'por', min(u.nombre)) INTO r
      FROM banco_dias d JOIN usuarios u ON u.id = d.cargado_por WHERE d.archivo_hash = v_hash HAVING count(*) > 0;
  END IF;
  RETURN jsonb_build_object('ok', true, 'ya_cargado', r);
END $f$;

CREATE OR REPLACE FUNCTION ia_lectura_registrar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_id bigint;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF p->>'tipo' NOT IN ('cierre_pdf','banco_excel') OR coalesce(p->>'hash', '') !~ '^[0-9a-f]{64}$' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Lectura inválida'); END IF;
  INSERT INTO ia_lecturas(tipo, archivo_nombre, archivo_hash, valido, motivo, resultado, uso, usuario_id)
  VALUES (p->>'tipo', left(p->>'nombre', 200), p->>'hash', coalesce((p->>'valido')::boolean, false), left(p->>'motivo', 500),
          p->'resultado', p->'uso', (yo->>'id')::int)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

-- ===================== cierre de turno: confirmar lo que leyó la IA (con o sin cambios) =====================
-- p: {lectura_id, fecha, turno, responsable, numero_cierre, hora_apertura, hora_cierre, total_ventas, efectivo_esperado,
--     efectivo_declarado, observacion, combustibles:[{producto_id, litros, precio, importe}], cobros:[{medio, detalle, cupones, importe}],
--     gastos:[{concepto, comprobante, importe}], otros_ingresos:[{concepto, importe}], cambios:[...]}
CREATE OR REPLACE FUNCTION cierre_confirmar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; l ia_lecturas; v_fecha date; v_turno text; v_id bigint; v_dias int; x jsonb;
  v_cobros numeric := 0; v_gastos numeric := 0; v_ventas numeric; v_esp numeric; v_dec numeric; v_dif numeric; v_alertas jsonb := '[]';
  v_estado text := 'confirmado'; v_prod int; v_lit numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;

  SELECT * INTO l FROM ia_lecturas WHERE id = (p->>'lectura_id')::bigint AND tipo = 'cierre_pdf';
  IF NOT FOUND OR (l.usuario_id <> (yo->>'id')::int AND NOT aud) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Volvé a subir el PDF: no encontramos la lectura'); END IF;
  IF l.confirmado_en IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Este PDF ya se confirmó'); END IF;
  IF NOT l.valido AND NOT aud THEN RETURN jsonb_build_object('ok', false, 'error', 'La IA no reconoció el PDF como un cierre de turno'); END IF;

  BEGIN v_fecha := (p->>'fecha')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
  IF v_fecha IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha del cierre'); END IF;
  IF v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'La fecha del cierre no puede ser futura'); END IF;
  v_dias := coalesce((param('dias_retroactivos'))::text::int, 7);
  IF NOT aud AND v_fecha < hoy_ar() - v_dias THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Solo podés cargar cierres de hasta ' || v_dias || ' días para atrás. Pedile al auditor que lo cargue.'); END IF;
  v_turno := p->>'turno';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(param('turnos')) t WHERE t = v_turno) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Elegí el turno'); END IF;
  IF EXISTS (SELECT 1 FROM cierres_turno WHERE fecha = v_fecha AND turno = v_turno AND estado <> 'anulado') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ya hay un cierre cargado para ' || to_char(v_fecha, 'DD/MM') || ' · ' || v_turno || '. Si está mal, anulalo primero.'); END IF;
  IF EXISTS (SELECT 1 FROM cierres_turno WHERE archivo_hash = l.archivo_hash AND estado <> 'anulado') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Este PDF ya se cargó'); END IF;

  -- totales (se recalculan acá: no se confía en lo que manda el navegador)
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_cobros FROM jsonb_array_elements(coalesce(p->'cobros', '[]')) e;
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_gastos FROM jsonb_array_elements(coalesce(p->'gastos', '[]')) e;
  v_ventas := ia_num(p->'total_ventas'); v_esp := ia_num(p->'efectivo_esperado'); v_dec := ia_num(p->'efectivo_declarado');
  v_dif := CASE WHEN v_esp IS NOT NULL AND v_dec IS NOT NULL THEN v_dec - v_esp END;
  IF v_dif IS NOT NULL AND abs(v_dif) > coalesce((param('tolerancia_caja'))::text::numeric, 500) THEN
    v_estado := 'observado';
    v_alertas := v_alertas || jsonb_build_object('tipo', 'caja', 'msg', 'Diferencia de caja de ' || to_char(v_dif, 'FMS999G999G990D00'));
  END IF;
  IF v_ventas IS NOT NULL AND abs(v_ventas - v_cobros) > greatest(1, v_ventas * 0.005) THEN
    v_alertas := v_alertas || jsonb_build_object('tipo', 'cuadre', 'msg', 'Los cobros no suman el total vendido');
  END IF;

  INSERT INTO cierres_turno(fecha, turno, responsable, numero_cierre, hora_apertura, hora_cierre, total_ventas, total_cobros, total_gastos,
      efectivo_esperado, efectivo_declarado, diferencia_caja, observacion, lectura_id, archivo_hash, editado, cambios, estado, cargado_por)
  VALUES (v_fecha, v_turno, nullif(left(trim(p->>'responsable'), 80), ''), nullif(left(trim(p->>'numero_cierre'), 40), ''),
      nullif(left(p->>'hora_apertura', 10), ''), nullif(left(p->>'hora_cierre', 10), ''), v_ventas, v_cobros, v_gastos,
      v_esp, v_dec, v_dif, nullif(left(trim(p->>'observacion'), 500), ''), l.id, l.archivo_hash,
      jsonb_array_length(coalesce(p->'cambios', '[]')) > 0, CASE WHEN jsonb_array_length(coalesce(p->'cambios', '[]')) > 0 THEN p->'cambios' END,
      v_estado, (yo->>'id')::int)
  RETURNING id INTO v_id;

  FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'combustibles', '[]')) LOOP
    v_prod := (x->>'producto_id')::int; v_lit := ia_num(x->'litros');
    IF v_prod IS NULL OR NOT EXISTS (SELECT 1 FROM productos_combustible WHERE id = v_prod) THEN
      RAISE EXCEPTION 'Elegí el producto de cada línea de combustible'; END IF;
    IF v_lit IS NULL OR v_lit < 0 THEN RAISE EXCEPTION 'Revisá los litros vendidos'; END IF;
    INSERT INTO cierre_combustible(cierre_id, producto_id, litros, precio, importe)
      VALUES (v_id, v_prod, v_lit, ia_num(x->'precio'), ia_num(x->'importe'))
      ON CONFLICT (cierre_id, producto_id) DO UPDATE SET litros = cierre_combustible.litros + EXCLUDED.litros,
        importe = coalesce(cierre_combustible.importe, 0) + coalesce(EXCLUDED.importe, 0);
    IF v_lit > 0 THEN
      INSERT INTO stock_movimientos(producto_id, fecha, tipo, litros, cierre_id, cargado_por, observacion)
        VALUES (v_prod, v_fecha, 'venta', -v_lit, v_id, (yo->>'id')::int, 'Cierre ' || v_turno);
    END IF;
  END LOOP;
  INSERT INTO cierre_cobros(cierre_id, medio, detalle, cupones, importe)
    SELECT v_id, left(e->>'medio', 40), nullif(left(trim(e->>'detalle'), 80), ''), (e->>'cupones')::int, ia_num(e->'importe')
      FROM jsonb_array_elements(coalesce(p->'cobros', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND coalesce(e->>'medio', '') <> '';
  INSERT INTO cierre_gastos(cierre_id, concepto, comprobante, importe)
    SELECT v_id, left(trim(e->>'concepto'), 120), nullif(left(trim(e->>'comprobante'), 60), ''), abs(ia_num(e->'importe'))
      FROM jsonb_array_elements(coalesce(p->'gastos', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND trim(coalesce(e->>'concepto', '')) <> '';
  INSERT INTO cierre_otros_ingresos(cierre_id, concepto, importe)
    SELECT v_id, left(trim(e->>'concepto'), 120), ia_num(e->'importe')
      FROM jsonb_array_elements(coalesce(p->'otros_ingresos', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND trim(coalesce(e->>'concepto', '')) <> '';

  UPDATE ia_lecturas SET confirmado_en = now() WHERE id = l.id;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'cierre_alta',
    jsonb_build_object('cierre', v_id, 'fecha', v_fecha, 'turno', v_turno, 'editado', jsonb_array_length(coalesce(p->'cambios', '[]')) > 0));
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'estado', v_estado, 'alertas', v_alertas, 'stock', stock_estado_json());
EXCEPTION
  WHEN raise_exception THEN RETURN jsonb_build_object('ok', false, 'error', coalesce(nullif(SQLERRM, ''), 'Revisá los datos'));
  WHEN invalid_text_representation OR numeric_value_out_of_range THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá los importes y cantidades');
END $f$;

CREATE OR REPLACE FUNCTION cierre_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_desde date; v_hasta date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_desde := coalesce((p->>'desde')::date, hoy_ar() - 30); v_hasta := coalesce((p->>'hasta')::date, hoy_ar());
  EXCEPTION WHEN others THEN v_desde := hoy_ar() - 30; v_hasta := hoy_ar(); END;
  IF p ? 'id' THEN
    RETURN jsonb_build_object('ok', true, 'cierre', (SELECT cierre_json(c) FROM cierres_turno c WHERE c.id = (p->>'id')::bigint));
  END IF;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta,
    'cierres', (SELECT coalesce(jsonb_agg(cierre_json(c, false) ORDER BY c.fecha DESC, c.turno DESC), '[]')
      FROM cierres_turno c WHERE c.fecha BETWEEN v_desde AND v_hasta AND (c.estado <> 'anulado' OR coalesce((p->>'anulados')::boolean, false))));
END $f$;

CREATE OR REPLACE FUNCTION cierre_anular(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; c cierres_turno; v_horas int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO c FROM cierres_turno WHERE id = (p->>'id')::bigint AND estado <> 'anulado';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No encontramos el cierre'); END IF;
  v_horas := coalesce((param('horas_edicion'))::text::int, 24);
  IF NOT aud AND (c.cargado_por <> (yo->>'id')::int OR c.creado_en < now() - make_interval(hours => v_horas)) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Solo podés anular tus cierres dentro de las ' || v_horas || ' horas. Pedíselo al auditor.'); END IF;
  IF length(trim(coalesce(p->>'motivo', ''))) < 3 THEN RETURN jsonb_build_object('ok', false, 'error', 'Escribí el motivo'); END IF;
  UPDATE cierres_turno SET estado = 'anulado', motivo_anulacion = left(trim(p->>'motivo'), 300), anulado_por = (yo->>'id')::int, anulado_en = now()
   WHERE id = c.id;
  DELETE FROM stock_movimientos WHERE cierre_id = c.id;        -- los litros vuelven al stock
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'cierre_anular', jsonb_build_object('cierre', c.id, 'motivo', p->>'motivo'));
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== stock: compras (remitos), mediciones de tanque y ajustes =====================
CREATE OR REPLACE FUNCTION stock_movimiento(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_tipo text := p->>'tipo'; v_fecha date; v_lit numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  IF v_tipo NOT IN ('compra','medicion','ajuste') THEN RETURN jsonb_build_object('ok', false, 'error', 'Tipo inválido'); END IF;
  IF v_tipo = 'ajuste' AND NOT aud THEN RETURN jsonb_build_object('ok', false, 'error', 'Los ajustes de stock los hace el auditor'); END IF;
  IF NOT EXISTS (SELECT 1 FROM productos_combustible WHERE id = (p->>'producto_id')::int AND activo) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Elegí el producto'); END IF;
  BEGIN v_fecha := (p->>'fecha')::date; v_lit := round((p->>'litros')::numeric, 2);
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha y los litros'); END;
  IF v_fecha IS NULL OR v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha'); END IF;
  IF v_lit IS NULL OR (v_tipo <> 'ajuste' AND v_lit <= 0) OR v_lit = 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá los litros'); END IF;
  IF v_tipo = 'compra' AND nullif(trim(p->>'comprobante'), '') IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Cargá el número de remito'); END IF;
  INSERT INTO stock_movimientos(producto_id, fecha, tipo, litros, comprobante, observacion, cargado_por)
    VALUES ((p->>'producto_id')::int, v_fecha, v_tipo, v_lit, nullif(left(trim(p->>'comprobante'), 60), ''),
            nullif(left(trim(p->>'observacion'), 300), ''), (yo->>'id')::int);
  RETURN jsonb_build_object('ok', true, 'stock', stock_estado_json());
END $f$;

CREATE OR REPLACE FUNCTION stock_estado(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true, 'stock', stock_estado_json(),
    'movimientos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'fecha', m.fecha, 'producto', p.nombre, 'tipo', m.tipo,
        'litros', m.litros, 'comprobante', m.comprobante, 'observacion', m.observacion, 'por', u.nombre) ORDER BY m.fecha DESC, m.id DESC), '[]')
      FROM (SELECT * FROM stock_movimientos WHERE tipo <> 'venta' ORDER BY fecha DESC, id DESC LIMIT 30) m
      JOIN productos_combustible p ON p.id = m.producto_id JOIN usuarios u ON u.id = m.cargado_por));
END $f$;

-- ===================== bancos: confirmar los totales por día que armó el sistema con la clasificación de la IA =====================
-- p: {lectura_id, banco, cuenta, reemplazar?, dias:[{fecha, saldo_inicial, saldo_final, grupos:[{grupo, subgrupo, creditos, debitos, cantidad}]}], cambios:[...]}
CREATE OR REPLACE FUNCTION banco_confirmar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; l ia_lecturas; v_banco text := p->>'banco'; v_cuenta text; d jsonb; v_fecha date; v_dia bigint;
  v_cred numeric; v_deb numeric; v_cant int; v_n int := 0; v_dias int; v_prev banco_dias; v_editado boolean;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO l FROM ia_lecturas WHERE id = (p->>'lectura_id')::bigint AND tipo = 'banco_excel';
  IF NOT FOUND OR (l.usuario_id <> (yo->>'id')::int AND NOT aud) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Volvé a subir el Excel: no encontramos la lectura'); END IF;
  IF l.confirmado_en IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Este Excel ya se confirmó'); END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(param('bancos_carga')) b WHERE b->>'codigo' = v_banco) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Elegí el banco'); END IF;
  v_cuenta := coalesce(nullif(left(trim(p->>'cuenta'), 40), ''), 'principal');
  v_dias := coalesce((param('dias_retroactivos'))::text::int, 7);
  v_editado := jsonb_array_length(coalesce(p->'cambios', '[]')) > 0;
  IF jsonb_array_length(coalesce(p->'dias', '[]')) = 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'No hay días para guardar'); END IF;

  FOR d IN SELECT * FROM jsonb_array_elements(p->'dias') LOOP
    BEGIN v_fecha := (d->>'fecha')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
    IF v_fecha IS NULL OR v_fecha > hoy_ar() THEN RAISE EXCEPTION USING MESSAGE = 'Revisá las fechas del extracto'; END IF;
    IF NOT aud AND v_fecha < hoy_ar() - greatest(v_dias, 31) THEN
      RAISE EXCEPTION USING MESSAGE = 'El extracto tiene días de hace más de ' || greatest(v_dias, 31) || ' días. Pedile al auditor que lo cargue.'; END IF;
    SELECT * INTO v_prev FROM banco_dias WHERE banco = v_banco AND cuenta = v_cuenta AND fecha = v_fecha;
    IF FOUND THEN
      IF NOT coalesce((p->>'reemplazar')::boolean, false) THEN
        RAISE EXCEPTION USING MESSAGE = 'Ya está cargado el ' || to_char(v_fecha, 'DD/MM/YYYY') || ' de este banco. Marcá "reemplazar" si querés pisarlo.'; END IF;
      IF NOT aud AND v_prev.cargado_por <> (yo->>'id')::int THEN
        RAISE EXCEPTION USING MESSAGE = 'El ' || to_char(v_fecha, 'DD/MM/YYYY') || ' lo cargó otra persona: solo el auditor puede reemplazarlo.'; END IF;
      DELETE FROM banco_dias WHERE id = v_prev.id;
    END IF;
    SELECT coalesce(sum(abs(ia_num(g->'creditos'))), 0), coalesce(sum(abs(ia_num(g->'debitos'))), 0), coalesce(sum((g->>'cantidad')::int), 0)
      INTO v_cred, v_deb, v_cant FROM jsonb_array_elements(coalesce(d->'grupos', '[]')) g;
    INSERT INTO banco_dias(banco, cuenta, fecha, saldo_inicial, saldo_final, creditos, debitos, movimientos, lectura_id, archivo_hash, editado, cargado_por)
      VALUES (v_banco, v_cuenta, v_fecha, ia_num(d->'saldo_inicial'), ia_num(d->'saldo_final'), v_cred, v_deb, v_cant, l.id, l.archivo_hash, v_editado, (yo->>'id')::int)
      RETURNING id INTO v_dia;
    INSERT INTO banco_grupos(dia_id, grupo, subgrupo, creditos, debitos, cantidad)
      SELECT v_dia, g->>'grupo', coalesce(left(trim(g->>'subgrupo'), 60), ''), sum(abs(coalesce(ia_num(g->'creditos'), 0))),
             sum(abs(coalesce(ia_num(g->'debitos'), 0))), sum(coalesce((g->>'cantidad')::int, 0))
        FROM jsonb_array_elements(coalesce(d->'grupos', '[]')) g
       GROUP BY g->>'grupo', coalesce(left(trim(g->>'subgrupo'), 60), '');
    v_n := v_n + 1;
  END LOOP;
  UPDATE ia_lecturas SET confirmado_en = now() WHERE id = l.id;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'banco_alta',
    jsonb_build_object('banco', v_banco, 'cuenta', v_cuenta, 'dias', v_n, 'editado', v_editado));
  RETURN jsonb_build_object('ok', true, 'dias', v_n);
EXCEPTION
  WHEN raise_exception THEN RETURN jsonb_build_object('ok', false, 'error', SQLERRM);
  WHEN check_violation THEN RETURN jsonb_build_object('ok', false, 'error', 'Hay un grupo de movimientos que no es válido');
  WHEN invalid_text_representation OR numeric_value_out_of_range THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá los importes');
END $f$;

CREATE OR REPLACE FUNCTION banco_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_desde date; v_hasta date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_desde := coalesce((p->>'desde')::date, hoy_ar() - 30); v_hasta := coalesce((p->>'hasta')::date, hoy_ar());
  EXCEPTION WHEN others THEN v_desde := hoy_ar() - 30; v_hasta := hoy_ar(); END;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta,
    'dias', (SELECT coalesce(jsonb_agg(to_jsonb(d) || jsonb_build_object('por', u.nombre,
        'grupos', (SELECT jsonb_agg(to_jsonb(g) - 'dia_id' ORDER BY g.grupo, g.subgrupo) FROM banco_grupos g WHERE g.dia_id = d.id))
      ORDER BY d.fecha DESC, d.banco), '[]')
      FROM banco_dias d JOIN usuarios u ON u.id = d.cargado_por
     WHERE d.fecha BETWEEN v_desde AND v_hasta AND (p->>'banco' IS NULL OR d.banco = p->>'banco')));
END $f$;

-- ===================== seguimiento de cobros: lo vendido por medio (cierres) contra lo acreditado (bancos) =====================
-- Prueba global por mes y por medio: no se concilia operación por operación.
-- Tarjetas: vendido en el mes vs acreditado en el banco (grupo "tarjetas"), con el saldo a cobrar estimado según el plazo de acreditación.
-- Transferencias / QR: vendido vs lo recibido en el banco el mismo día (por día).
CREATE OR REPLACE FUNCTION seguimiento_cobros(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_anio int; v_mes int; v_desde date; v_hasta date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_anio := coalesce((p->>'anio')::int, extract(year FROM hoy_ar())::int);
  v_mes := coalesce((p->>'mes')::int, extract(month FROM hoy_ar())::int);
  v_desde := make_date(v_anio, v_mes, 1); v_hasta := (v_desde + interval '1 month - 1 day')::date;
  RETURN jsonb_build_object('ok', true, 'anio', v_anio, 'mes', v_mes, 'plazos', param('plazos_acreditacion'),
    -- por medio: vendido en los cierres vs acreditado en bancos en el mes
    'medios', (
      WITH v AS (SELECT o.medio, sum(o.importe) vendido, sum(coalesce(o.cupones, 0)) cupones
                   FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id
                  WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta GROUP BY o.medio),
           b AS (SELECT CASE g.grupo WHEN 'tarjetas' THEN 'tarjetas' WHEN 'qr_billeteras' THEN 'QR / Mercado Pago'
                          WHEN 'transferencias_recibidas' THEN 'Transferencia' WHEN 'depositos_efectivo' THEN 'Efectivo' END medio,
                        sum(g.creditos) acreditado
                   FROM banco_grupos g JOIN banco_dias d ON d.id = g.dia_id
                  WHERE d.fecha BETWEEN v_desde AND v_hasta AND g.grupo IN ('tarjetas','qr_billeteras','transferencias_recibidas','depositos_efectivo')
                  GROUP BY 1),
           m AS (SELECT CASE WHEN v.medio ILIKE 'tarjeta%' THEN 'tarjetas' ELSE v.medio END clave, sum(v.vendido) vendido, sum(v.cupones) cupones
                   FROM v GROUP BY 1)
      SELECT coalesce(jsonb_agg(jsonb_build_object('medio', coalesce(m.clave, b.medio), 'vendido', coalesce(m.vendido, 0),
          'acreditado', coalesce(b.acreditado, 0), 'diferencia', coalesce(b.acreditado, 0) - coalesce(m.vendido, 0), 'cupones', m.cupones)
        ORDER BY coalesce(m.vendido, 0) DESC), '[]')
      FROM m FULL JOIN b ON b.medio = m.clave),
    -- tarjetas por marca (detalle del cierre vs subgrupo del banco)
    'tarjetas', (
      WITH v AS (SELECT upper(coalesce(nullif(split_part(o.detalle, ' ', 1), ''), 'SIN MARCA')) marca, o.medio, sum(o.importe) vendido
                   FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id
                  WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta AND o.medio ILIKE 'tarjeta%' GROUP BY 1, 2),
           b AS (SELECT upper(coalesce(nullif(split_part(g.subgrupo, ' ', 1), ''), 'SIN MARCA')) marca, sum(g.creditos) acreditado, sum(g.debitos) descuentos
                   FROM banco_grupos g JOIN banco_dias d ON d.id = g.dia_id
                  WHERE d.fecha BETWEEN v_desde AND v_hasta AND g.grupo = 'tarjetas' GROUP BY 1)
      SELECT coalesce(jsonb_agg(jsonb_build_object('marca', coalesce(v.marca, b.marca), 'medio', v.medio, 'vendido', coalesce(v.vendido, 0),
          'acreditado', coalesce(b.acreditado, 0), 'descuentos', coalesce(b.descuentos, 0)) ORDER BY coalesce(v.vendido, 0) DESC), '[]')
      FROM (SELECT marca, string_agg(DISTINCT medio, ', ') medio, sum(vendido) vendido FROM v GROUP BY marca) v FULL JOIN b ON b.marca = v.marca),
    -- por día: transferencias y QR vendidos vs recibidos (se acreditan en el día)
    'dias', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', f.fecha,
          'transf_vendido', (SELECT coalesce(sum(o.importe), 0) FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id
                              WHERE c.estado <> 'anulado' AND c.fecha = f.fecha AND o.medio = 'Transferencia'),
          'transf_banco', (SELECT coalesce(sum(g.creditos), 0) FROM banco_grupos g JOIN banco_dias d ON d.id = g.dia_id
                              WHERE d.fecha = f.fecha AND g.grupo = 'transferencias_recibidas'),
          'tarjeta_vendido', (SELECT coalesce(sum(o.importe), 0) FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id
                              WHERE c.estado <> 'anulado' AND c.fecha = f.fecha AND o.medio ILIKE 'tarjeta%'),
          'tarjeta_banco', (SELECT coalesce(sum(g.creditos), 0) FROM banco_grupos g JOIN banco_dias d ON d.id = g.dia_id
                              WHERE d.fecha = f.fecha AND g.grupo = 'tarjetas'),
          'cierres', (SELECT count(*) FROM cierres_turno c WHERE c.estado <> 'anulado' AND c.fecha = f.fecha),
          'bancos', (SELECT count(*) FROM banco_dias d WHERE d.fecha = f.fecha)) ORDER BY f.fecha), '[]')
      FROM (SELECT generate_series(v_desde, least(v_hasta, hoy_ar()), '1 day')::date AS fecha) f),
    -- tarjetas a cobrar: todo lo vendido con tarjeta (desde el primer extracto cargado) menos todo lo acreditado
    'a_cobrar', (
      WITH ini AS (SELECT min(fecha) f FROM banco_dias)
      SELECT jsonb_build_object('desde', (SELECT f FROM ini),
        'vendido', (SELECT coalesce(sum(o.importe), 0) FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id, ini
                     WHERE c.estado <> 'anulado' AND o.medio ILIKE 'tarjeta%' AND c.fecha >= ini.f),
        'acreditado', (SELECT coalesce(sum(g.creditos), 0) FROM banco_grupos g JOIN banco_dias d ON d.id = g.dia_id WHERE g.grupo = 'tarjetas'),
        'vencido', (SELECT coalesce(sum(o.importe), 0) FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id, ini
                     WHERE c.estado <> 'anulado' AND o.medio ILIKE 'tarjeta%' AND c.fecha >= ini.f
                       AND c.fecha + coalesce((param('plazos_acreditacion')->>o.medio)::int, 10) * 7 / 5 < hoy_ar()))));
END $f$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION ia_num(jsonb), cierre_json(cierres_turno, boolean), stock_estado_json(), carga_pendientes_json(int),
  cargaia_inicio(text, jsonb), operario_pendientes(text, jsonb), ia_lectura_previa(text, jsonb),
  ia_lectura_registrar(text, jsonb), cierre_confirmar(text, jsonb), cierre_listar(text, jsonb), cierre_anular(text, jsonb),
  stock_movimiento(text, jsonb), stock_estado(text, jsonb), banco_confirmar(text, jsonb), banco_listar(text, jsonb),
  seguimiento_cobros(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cargaia_inicio(text, jsonb), operario_pendientes(text, jsonb), ia_lectura_previa(text, jsonb),
  ia_lectura_registrar(text, jsonb), cierre_confirmar(text, jsonb), cierre_listar(text, jsonb), cierre_anular(text, jsonb),
  stock_movimiento(text, jsonb), stock_estado(text, jsonb), banco_confirmar(text, jsonb), banco_listar(text, jsonb),
  seguimiento_cobros(text, jsonb) TO portal_api;

COMMIT;
