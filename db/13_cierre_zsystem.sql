-- CPN² · El Portal de Cafayate · Cierre de turno de Z-System (el sistema de la playa)
-- Adapta la carga con IA del cierre de turno al PDF "Reimpresión de cierre de turno" de Z-System:
--   1. El cierre guarda el resumen tal como lo arma Z-System: total bruto − remitos − gastos − tiradas − tarjetas
--      − cheques − créditos − tickets = total a rendir; declarado en efectivo; faltante o sobrante.
--      El número de cierre (3764, 3779...) es la clave: una reimpresión del mismo cierre no se carga dos veces.
--   2. Tiradas: cada entrega de dinero del playero al encargado, con su número. Se avisa si falta alguno en la numeración.
--   3. Remitos: uno por fila, con el cliente (catálogo clientes_remito). Ya no se cargan como medio de cobro.
--   4. Gastos: quién los pagó y su concepto (catálogo conceptos_gasto, fijo / variable, lo clasifica el auditor).
--   5. Totalizadores de los surtidores: controlan los litros vendidos de cada producto.
-- Migración aditiva: no borra tablas ni columnas. Se corre como portal_owner después de 12_carga_ia.sql. Se puede volver a correr.
-- Los cierres cargados antes quedan con sistema = 'generico' y se siguen viendo igual.

BEGIN;

-- ===================== parámetros =====================
INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('inicio_turnos', '["06:00","14:00","22:00"]',
     'Hora de inicio de cada turno, en el mismo orden que "turnos": con la hora "Desde" del cierre se elige el turno')
ON CONFLICT (clave) DO NOTHING;

-- productos: cómo los nombra Z-System
UPDATE productos_combustible p SET alias = p.alias || array(SELECT unnest(x.nuevos) EXCEPT SELECT unnest(p.alias))
  FROM (VALUES ('Nafta Súper', '{"SUPER MAX"}'::text[]), ('Gasoil', '{"DIESEL MAX"}'::text[]),
               ('Nafta Premium', '{"NAFTA PREMIUM","NAFTA PREMI"}'::text[]), ('Gasoil Premium', '{"DIESEL PREMIUM","DIESEL PREM"}'::text[])) x(nombre, nuevos)
 WHERE p.nombre = x.nombre;

-- ===================== cierre de turno: el resumen de Z-System =====================
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS sistema text NOT NULL DEFAULT 'generico';
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS centro_costo text;              -- C.Costo (Playa)
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS desde timestamp;                -- hora local de Salta, como figura en el PDF
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS hasta timestamp;
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS empleados text[];
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS facturas int;
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS tickets int;
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS despachos int;
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS estado_origen text;             -- "CERRADO A CONTROLAR"
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS importe_combustibles numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS ventas_stock numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS bajas numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS ingresos_efectivo numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS total_bruto numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS total_remitos numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS total_tiradas numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS total_tarjetas numeric(16,2);
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS total_a_rendir numeric(16,2);   -- calculado: bruto − remitos − gastos − tiradas − cobros
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS resumen_pdf jsonb;              -- el resumen tal como lo imprimió Z-System
ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS facturado jsonb;                -- TICK FACT Y REM DE COMBUSTIBLE, por producto
DO $$ BEGIN
  ALTER TABLE cierres_turno ADD CONSTRAINT cierres_turno_sistema_chk CHECK (sistema IN ('generico','zsystem'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE UNIQUE INDEX IF NOT EXISTS cierres_turno_numero_zs ON cierres_turno(coalesce(centro_costo, ''), numero_cierre)
  WHERE sistema = 'zsystem' AND estado <> 'anulado';

-- tarjetas: número de cupón / lote
ALTER TABLE cierre_cobros ADD COLUMN IF NOT EXISTS lote text;

-- ===================== tiradas =====================
CREATE TABLE IF NOT EXISTS cierre_tiradas (
  id bigserial PRIMARY KEY,
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  comprobante text NOT NULL,                    -- 00010-00005504
  punto_venta int, numero int,                  -- 10, 5504 (para controlar la numeración)
  empleado text,                                -- quién la entregó
  importe numeric(16,2) NOT NULL CHECK (importe >= 0),
  deposito_id bigint                            -- se completa cuando se arme el recorrido caja del encargado -> depósito -> banco
);
CREATE INDEX IF NOT EXISTS cierre_tiradas_num ON cierre_tiradas(punto_venta, numero);
CREATE INDEX IF NOT EXISTS cierre_tiradas_cierre ON cierre_tiradas(cierre_id);

-- ===================== remitos por cliente =====================
CREATE TABLE IF NOT EXISTS clientes_remito (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,                  -- como lo ve el operario
  alias text[] NOT NULL DEFAULT '{}',           -- cómo puede aparecer en el PDF (Z-System corta el nombre)
  cuit text,
  activo boolean NOT NULL DEFAULT true,
  creado_por int REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS cierre_remitos (
  id bigserial PRIMARY KEY,
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  comprobante text NOT NULL,                    -- 00010-00005908
  punto_venta int, numero int,
  cliente_id int NOT NULL REFERENCES clientes_remito(id),
  cliente_texto text,                           -- como figura en el PDF
  importe numeric(16,2) NOT NULL CHECK (importe >= 0),
  cobrado_en date,                              -- se completa cuando se registre la cobranza
  cobranza_ref text
);
CREATE INDEX IF NOT EXISTS cierre_remitos_cliente ON cierre_remitos(cliente_id);
CREATE INDEX IF NOT EXISTS cierre_remitos_num ON cierre_remitos(punto_venta, numero);
CREATE INDEX IF NOT EXISTS cierre_remitos_cierre ON cierre_remitos(cierre_id);

-- ===================== gastos: concepto fijo / variable =====================
CREATE TABLE IF NOT EXISTS conceptos_gasto (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,                  -- MERIENDA
  alias text[] NOT NULL DEFAULT '{}',
  tipo text NOT NULL DEFAULT 'sin_clasificar' CHECK (tipo IN ('fijo','variable','sin_clasificar')),
  rubro text,
  creado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cierre_gastos ADD COLUMN IF NOT EXISTS empleado text;
ALTER TABLE cierre_gastos ADD COLUMN IF NOT EXISTS concepto_id int REFERENCES conceptos_gasto(id);

-- ===================== totalizadores de los surtidores =====================
CREATE TABLE IF NOT EXISTS cierre_totalizadores (
  cierre_id bigint NOT NULL REFERENCES cierres_turno(id) ON DELETE CASCADE,
  surtidor int NOT NULL,                        -- Nr del PDF (manguera)
  producto_id int REFERENCES productos_combustible(id),
  producto_texto text,
  inicial numeric(14,2) NOT NULL,
  final numeric(14,2) NOT NULL,
  PRIMARY KEY (cierre_id, surtidor)
);

-- ===================== utilidades =====================
-- importe con formato argentino (1.234.567,89), sin depender del idioma de la base
CREATE OR REPLACE FUNCTION num_ar(v numeric) RETURNS text LANGUAGE sql IMMUTABLE
AS $f$ SELECT translate(to_char(v, 'FM999,999,999,990.00'), ',.', '.,') $f$;

CREATE OR REPLACE FUNCTION txt_clave(t text) RETURNS text LANGUAGE sql IMMUTABLE
AS $f$ SELECT nullif(regexp_replace(upper(trim(coalesce(t, ''))), '\s+', ' ', 'g'), '') $f$;

-- "00010-00005504" -> {10, 5504}
CREATE OR REPLACE FUNCTION comprobante_partes(t text, OUT punto_venta int, OUT numero int) LANGUAGE plpgsql IMMUTABLE
AS $f$ DECLARE m text[];
BEGIN
  m := regexp_match(coalesce(t, ''), '^\s*(\d{1,6})\s*-\s*(\d{1,10})\s*$');
  IF m IS NOT NULL THEN punto_venta := m[1]::int; numero := m[2]::bigint::int; END IF;
EXCEPTION WHEN others THEN punto_venta := NULL; numero := NULL;
END $f$;

-- cliente del remito: por id, o por nombre / alias; si no existe se crea.
-- p_pdf: cómo figura en el PDF; si el operario lo asignó a un cliente con otro nombre, queda como alias (la próxima vez se reconoce solo)
CREATE OR REPLACE FUNCTION cliente_remito_resolver(p_id int, p_texto text, p_usuario int, p_pdf text DEFAULT NULL) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$ DECLARE v_id int; k text := txt_clave(p_texto); kp text := txt_clave(p_pdf);
BEGIN
  IF p_id IS NOT NULL THEN SELECT id INTO v_id FROM clientes_remito WHERE id = p_id; END IF;
  IF v_id IS NULL THEN
    IF k IS NULL THEN RAISE EXCEPTION 'Falta el cliente de un remito'; END IF;
    SELECT id INTO v_id FROM clientes_remito WHERE txt_clave(nombre) = k OR k = ANY (SELECT txt_clave(a) FROM unnest(alias) a) ORDER BY id LIMIT 1;
    IF NOT FOUND THEN
      INSERT INTO clientes_remito(nombre, creado_por) VALUES (left(regexp_replace(trim(p_texto), '\s+', ' ', 'g'), 120), p_usuario) RETURNING id INTO v_id;
    END IF;
  END IF;
  IF kp IS NOT NULL THEN
    UPDATE clientes_remito SET alias = alias || left(kp, 120)
     WHERE id = v_id AND txt_clave(nombre) <> kp AND NOT kp = ANY (SELECT txt_clave(a) FROM unnest(alias) a);
  END IF;
  RETURN v_id;
END $f$;

CREATE OR REPLACE FUNCTION concepto_gasto_resolver(p_texto text) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$ DECLARE v_id int; k text := txt_clave(p_texto);
BEGIN
  IF k IS NULL THEN RETURN NULL; END IF;
  SELECT id INTO v_id FROM conceptos_gasto WHERE txt_clave(nombre) = k OR k = ANY (SELECT txt_clave(a) FROM unnest(alias) a) ORDER BY id LIMIT 1;
  IF NOT FOUND THEN INSERT INTO conceptos_gasto(nombre) VALUES (left(k, 120)) RETURNING id INTO v_id; END IF;
  RETURN v_id;
END $f$;

-- huecos en la numeración de tiradas entre p_desde y p_hasta (sólo cierres no anulados)
CREATE OR REPLACE FUNCTION tiradas_huecos_json(p_desde date, p_hasta date) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH t AS (
    SELECT x.punto_venta, x.numero, c.fecha, c.turno, c.numero_cierre,
           lag(x.numero) OVER w AS ant, lag(c.numero_cierre) OVER w AS ant_cierre
      FROM cierre_tiradas x JOIN cierres_turno c ON c.id = x.cierre_id
     WHERE c.estado <> 'anulado' AND x.numero IS NOT NULL AND c.fecha BETWEEN p_desde AND p_hasta
    WINDOW w AS (PARTITION BY x.punto_venta ORDER BY x.numero))
  SELECT coalesce(jsonb_agg(jsonb_build_object('punto_venta', punto_venta, 'desde', ant + 1, 'hasta', numero - 1,
      'cantidad', numero - ant - 1, 'antes_de', numero_cierre, 'despues_de', ant_cierre, 'fecha', fecha) ORDER BY punto_venta, numero), '[]')
    FROM t WHERE ant IS NOT NULL AND numero - ant > 1
$f$;

CREATE OR REPLACE FUNCTION cierre_json(c cierres_turno, p_detalle boolean DEFAULT true) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT to_jsonb(c) - 'cambios' - 'resumen_pdf' - 'facturado' || jsonb_build_object(
    'cargado_por_nombre', (SELECT nombre FROM usuarios WHERE id = c.cargado_por),
    'litros', (SELECT coalesce(sum(litros), 0) FROM cierre_combustible WHERE cierre_id = c.id))
  || CASE WHEN p_detalle THEN jsonb_build_object('cambios', c.cambios, 'resumen_pdf', c.resumen_pdf, 'facturado', c.facturado,
    'combustibles', (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', x.producto_id, 'producto', p.nombre,
        'litros', x.litros, 'precio', x.precio, 'importe', x.importe) ORDER BY p.orden), '[]')
      FROM cierre_combustible x JOIN productos_combustible p ON p.id = x.producto_id WHERE x.cierre_id = c.id),
    'cobros', (SELECT coalesce(jsonb_agg(jsonb_build_object('medio', medio, 'detalle', detalle, 'lote', lote, 'cupones', cupones, 'importe', importe) ORDER BY id), '[]')
      FROM cierre_cobros WHERE cierre_id = c.id),
    'gastos', (SELECT coalesce(jsonb_agg(jsonb_build_object('concepto', g.concepto, 'concepto_id', g.concepto_id, 'tipo', k.tipo,
        'comprobante', g.comprobante, 'empleado', g.empleado, 'importe', g.importe) ORDER BY g.id), '[]')
      FROM cierre_gastos g LEFT JOIN conceptos_gasto k ON k.id = g.concepto_id WHERE g.cierre_id = c.id),
    'otros_ingresos', (SELECT coalesce(jsonb_agg(jsonb_build_object('concepto', concepto, 'importe', importe) ORDER BY id), '[]')
      FROM cierre_otros_ingresos WHERE cierre_id = c.id),
    'tiradas', (SELECT coalesce(jsonb_agg(jsonb_build_object('comprobante', comprobante, 'empleado', empleado, 'importe', importe) ORDER BY punto_venta, numero, id), '[]')
      FROM cierre_tiradas WHERE cierre_id = c.id),
    'remitos', (SELECT coalesce(jsonb_agg(jsonb_build_object('comprobante', r.comprobante, 'cliente_id', r.cliente_id, 'cliente', k.nombre,
        'cliente_texto', r.cliente_texto, 'importe', r.importe, 'cobrado_en', r.cobrado_en) ORDER BY r.punto_venta, r.numero, r.id), '[]')
      FROM cierre_remitos r JOIN clientes_remito k ON k.id = r.cliente_id WHERE r.cierre_id = c.id),
    'totalizadores', (SELECT coalesce(jsonb_agg(jsonb_build_object('surtidor', surtidor, 'producto_id', producto_id, 'producto_texto', producto_texto,
        'inicial', inicial, 'final', final) ORDER BY surtidor), '[]')
      FROM cierre_totalizadores WHERE cierre_id = c.id)) ELSE '{}'::jsonb END
$f$;

-- ===================== API: datos para armar el panel (agrega horarios, clientes y conceptos de gasto) =====================
CREATE OR REPLACE FUNCTION cargaia_inicio(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true, 'usuario', yo, 'hoy', hoy_ar(), 'auditor', (yo->>'puede_ver_auditoria')::boolean,
    'turnos', param('turnos'), 'inicio_turnos', param('inicio_turnos'), 'medios_pago', param('medios_pago'), 'bancos', param('bancos_carga'),
    'plazos', param('plazos_acreditacion'), 'tolerancia_caja', param('tolerancia_caja'),
    'dias_retroactivos', param('dias_retroactivos'),
    'productos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'alias', alias) ORDER BY orden), '[]')
                  FROM productos_combustible WHERE activo),
    'clientes_remito', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'alias', alias) ORDER BY nombre), '[]')
                  FROM clientes_remito WHERE activo),
    'grupos_banco', '["tarjetas","qr_billeteras","transferencias_recibidas","depositos_efectivo","transferencias_enviadas","pago_combustible","sueldos","impuestos","comisiones_gastos","prestamos","debitos_automaticos","cheques","otros_creditos","otros_debitos"]'::jsonb,
    'pendientes', carga_pendientes_json(),
    'stock', stock_estado_json(),
    'ultimos_cierres', (SELECT coalesce(jsonb_agg(cierre_json(c, false) ORDER BY c.fecha DESC, c.turno DESC), '[]')
       FROM (SELECT * FROM cierres_turno WHERE estado <> 'anulado' ORDER BY fecha DESC, id DESC LIMIT 10) c),
    'ultimos_bancos', (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.fecha DESC, x.banco), '[]')
       FROM (SELECT id, banco, cuenta, fecha, saldo_inicial, saldo_final, creditos, debitos, movimientos FROM banco_dias ORDER BY fecha DESC, id DESC LIMIT 10) x));
END $f$;

-- ===================== cierre de turno: confirmar (genérico o Z-System) =====================
-- p (además de lo de 12_carga_ia.sql):
--   sistema: 'zsystem' | 'generico'
--   Z-System: centro_costo, desde, hasta ('YYYY-MM-DD HH:MM:SS'), empleados[], facturas, tickets, despachos, estado_origen,
--     resumen: {combustibles, ventas_stock, bajas, ingresos_efectivo, total_bruto, remitos, gastos, tiradas, tarjetas,
--               cheques, creditos, tickets, total_a_rendir, declarado}   (tal como lo imprimió Z-System, para controlar)
--     tiradas:[{comprobante, empleado, importe}], remitos:[{comprobante, cliente_id, cliente, cliente_texto (como figura en el PDF), importe}],
--     gastos:[{concepto, comprobante, empleado, importe}], cobros:[{medio, detalle, lote, cupones, importe}],
--     totalizadores:[{surtidor, producto_id, producto_texto, inicial, final}], facturado:[{producto_texto, cantidad, importe}]
CREATE OR REPLACE FUNCTION cierre_confirmar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; l ia_lecturas; v_fecha date; v_turno text; v_id bigint; v_dias int; x jsonb; v_uid int;
  v_cobros numeric := 0; v_gastos numeric := 0; v_remitos numeric := 0; v_tiradas numeric := 0; v_tarjetas numeric := 0;
  v_comb numeric := 0; v_otros numeric := 0; v_bruto numeric; v_ventas numeric; v_esp numeric; v_dec numeric; v_dif numeric;
  v_alertas jsonb := '[]'; v_estado text := 'confirmado'; v_prod int; v_lit numeric; v_tol numeric;
  zs boolean := p->>'sistema' = 'zsystem'; v_num text; v_cc text; v_desde timestamp; v_hasta timestamp; r jsonb; v_pdf numeric;
  pv int; nro int; v_prev int; v_txt text;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  v_tol := coalesce((param('tolerancia_caja'))::text::numeric, 500);

  SELECT * INTO l FROM ia_lecturas WHERE id = (p->>'lectura_id')::bigint AND tipo = 'cierre_pdf';
  IF NOT FOUND OR (l.usuario_id <> v_uid AND NOT aud) THEN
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

  v_num := nullif(left(trim(p->>'numero_cierre'), 40), '');
  v_cc := nullif(left(trim(p->>'centro_costo'), 60), '');
  IF zs THEN
    IF v_num IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Falta el número de cierre'); END IF;
    IF EXISTS (SELECT 1 FROM cierres_turno WHERE sistema = 'zsystem' AND coalesce(centro_costo, '') = coalesce(v_cc, '')
                  AND numero_cierre = v_num AND estado <> 'anulado') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'El cierre N° ' || v_num || ' ya está cargado (puede ser una reimpresión).'); END IF;
    BEGIN v_desde := (p->>'desde')::timestamp; EXCEPTION WHEN others THEN v_desde := NULL; END;
    BEGIN v_hasta := (p->>'hasta')::timestamp; EXCEPTION WHEN others THEN v_hasta := NULL; END;
  END IF;

  -- totales (se recalculan acá con el detalle: no se confía en lo que manda el navegador)
  SELECT coalesce(sum(ia_num(e->'importe')), 0), coalesce(sum(ia_num(e->'importe')) FILTER (WHERE e->>'medio' ILIKE 'tarjeta%'), 0)
    INTO v_cobros, v_tarjetas FROM jsonb_array_elements(coalesce(p->'cobros', '[]')) e WHERE coalesce(e->>'medio', '') <> '';
  SELECT coalesce(sum(abs(ia_num(e->'importe'))), 0) INTO v_gastos FROM jsonb_array_elements(coalesce(p->'gastos', '[]')) e;
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_remitos FROM jsonb_array_elements(coalesce(p->'remitos', '[]')) e;
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_tiradas FROM jsonb_array_elements(coalesce(p->'tiradas', '[]')) e;
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_comb FROM jsonb_array_elements(coalesce(p->'combustibles', '[]')) e;
  SELECT coalesce(sum(ia_num(e->'importe')), 0) INTO v_otros FROM jsonb_array_elements(coalesce(p->'otros_ingresos', '[]')) e;
  v_dec := ia_num(p->'efectivo_declarado');

  IF zs THEN
    r := coalesce(p->'resumen', '{}');
    -- total bruto: el del PDF; si no vino, combustible + ventas de stock + ingresos de efectivo − bajas
    v_bruto := coalesce(ia_num(r->'total_bruto'), v_comb + v_otros + coalesce(ia_num(r->'ingresos_efectivo'), 0) - coalesce(ia_num(r->'bajas'), 0));
    v_ventas := v_bruto;
    v_esp := v_bruto - v_remitos - v_gastos - v_tiradas - v_cobros;
    -- cada total del resumen contra la suma de su detalle
    FOR x IN SELECT * FROM jsonb_array_elements(jsonb_build_array(
        jsonb_build_array('combustibles', 'Combustibles', v_comb), jsonb_build_array('ventas_stock', 'Ventas de stock', v_otros),
        jsonb_build_array('remitos', 'Remitos', v_remitos), jsonb_build_array('gastos', 'Gastos', v_gastos),
        jsonb_build_array('tiradas', 'Tiradas', v_tiradas), jsonb_build_array('tarjetas', 'Tarjetas', v_tarjetas),
        jsonb_build_array('total_a_rendir', 'Total a rendir', v_esp))) LOOP
      v_pdf := ia_num(r->(x->>0));
      IF v_pdf IS NOT NULL AND abs(v_pdf - (x->>2)::numeric) > 1 THEN
        v_alertas := v_alertas || jsonb_build_object('tipo', 'cuadre', 'msg', (x->>1) || ': el detalle suma ' ||
          num_ar((x->>2)::numeric) || ' y el resumen del PDF dice ' || num_ar(v_pdf));
      END IF;
    END LOOP;
  ELSE
    v_ventas := ia_num(p->'total_ventas'); v_esp := ia_num(p->'efectivo_esperado');
    IF v_ventas IS NOT NULL AND abs(v_ventas - v_cobros) > greatest(1, v_ventas * 0.005) THEN
      v_alertas := v_alertas || jsonb_build_object('tipo', 'cuadre', 'msg', 'Los cobros no suman el total vendido');
    END IF;
  END IF;
  v_dif := CASE WHEN v_esp IS NOT NULL AND v_dec IS NOT NULL THEN v_dec - v_esp END;
  IF v_dif IS NOT NULL AND abs(v_dif) > v_tol THEN
    v_estado := 'observado';
    v_alertas := v_alertas || jsonb_build_object('tipo', 'caja', 'msg', CASE WHEN v_dif < 0 THEN 'Faltante' ELSE 'Sobrante' END ||
      ' de caja de ' || num_ar(abs(v_dif)));
  END IF;

  INSERT INTO cierres_turno(fecha, turno, responsable, numero_cierre, hora_apertura, hora_cierre, total_ventas, total_cobros, total_gastos,
      efectivo_esperado, efectivo_declarado, diferencia_caja, observacion, lectura_id, archivo_hash, editado, cambios, estado, cargado_por,
      sistema, centro_costo, desde, hasta, empleados, facturas, tickets, despachos, estado_origen,
      importe_combustibles, ventas_stock, bajas, ingresos_efectivo, total_bruto, total_remitos, total_tiradas, total_tarjetas, total_a_rendir,
      resumen_pdf, facturado)
  VALUES (v_fecha, v_turno, nullif(left(trim(p->>'responsable'), 80), ''), v_num,
      coalesce(nullif(left(p->>'hora_apertura', 10), ''), to_char(v_desde, 'HH24:MI')), coalesce(nullif(left(p->>'hora_cierre', 10), ''), to_char(v_hasta, 'HH24:MI')),
      v_ventas, v_cobros, v_gastos, v_esp, v_dec, v_dif, nullif(left(trim(p->>'observacion'), 500), ''), l.id, l.archivo_hash,
      jsonb_array_length(coalesce(p->'cambios', '[]')) > 0, CASE WHEN jsonb_array_length(coalesce(p->'cambios', '[]')) > 0 THEN p->'cambios' END,
      v_estado, v_uid,
      CASE WHEN zs THEN 'zsystem' ELSE 'generico' END, v_cc, v_desde, v_hasta,
      CASE WHEN zs THEN array(SELECT left(trim(e), 80) FROM jsonb_array_elements_text(coalesce(p->'empleados', '[]')) e WHERE trim(e) <> '' LIMIT 20) END,
      CASE WHEN zs THEN (p->>'facturas')::int END, CASE WHEN zs THEN (p->>'tickets')::int END, CASE WHEN zs THEN (p->>'despachos')::int END,
      CASE WHEN zs THEN nullif(left(trim(p->>'estado_origen'), 60), '') END,
      CASE WHEN zs THEN v_comb END, CASE WHEN zs THEN v_otros END, CASE WHEN zs THEN ia_num(r->'bajas') END,
      CASE WHEN zs THEN ia_num(r->'ingresos_efectivo') END, CASE WHEN zs THEN v_bruto END,
      CASE WHEN zs THEN v_remitos END, CASE WHEN zs THEN v_tiradas END, CASE WHEN zs THEN v_tarjetas END, CASE WHEN zs THEN v_esp END,
      CASE WHEN zs THEN r END, CASE WHEN zs AND jsonb_typeof(p->'facturado') = 'array' THEN p->'facturado' END)
  RETURNING id INTO v_id;

  -- combustible y stock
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
        VALUES (v_prod, v_fecha, 'venta', -v_lit, v_id, v_uid, 'Cierre ' || v_turno || coalesce(' N° ' || v_num, ''));
    END IF;
  END LOOP;

  INSERT INTO cierre_cobros(cierre_id, medio, detalle, lote, cupones, importe)
    SELECT v_id, left(e->>'medio', 40), nullif(left(trim(e->>'detalle'), 80), ''), nullif(left(trim(e->>'lote'), 40), ''),
           (e->>'cupones')::int, ia_num(e->'importe')
      FROM jsonb_array_elements(coalesce(p->'cobros', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND coalesce(e->>'medio', '') <> '';
  INSERT INTO cierre_gastos(cierre_id, concepto, comprobante, empleado, concepto_id, importe)
    SELECT v_id, left(trim(e->>'concepto'), 120), nullif(left(trim(e->>'comprobante'), 60), ''), nullif(left(trim(e->>'empleado'), 80), ''),
           concepto_gasto_resolver(e->>'concepto'), abs(ia_num(e->'importe'))
      FROM jsonb_array_elements(coalesce(p->'gastos', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND trim(coalesce(e->>'concepto', '')) <> '';
  INSERT INTO cierre_otros_ingresos(cierre_id, concepto, importe)
    SELECT v_id, left(trim(e->>'concepto'), 120), ia_num(e->'importe')
      FROM jsonb_array_elements(coalesce(p->'otros_ingresos', '[]')) e WHERE ia_num(e->'importe') IS NOT NULL AND trim(coalesce(e->>'concepto', '')) <> '';

  -- remitos: uno por fila, con su cliente
  FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'remitos', '[]')) LOOP
    IF ia_num(x->'importe') IS NULL THEN CONTINUE; END IF;
    v_txt := nullif(left(trim(x->>'comprobante'), 40), '');
    IF v_txt IS NULL THEN RAISE EXCEPTION 'Falta el número de un remito'; END IF;
    SELECT cp.punto_venta, cp.numero INTO pv, nro FROM comprobante_partes(v_txt) cp;
    IF EXISTS (SELECT 1 FROM cierre_remitos r2 JOIN cierres_turno c2 ON c2.id = r2.cierre_id
                WHERE c2.estado <> 'anulado' AND (r2.comprobante = v_txt OR (nro IS NOT NULL AND r2.punto_venta = pv AND r2.numero = nro))) THEN
      RAISE EXCEPTION 'El remito % ya está cargado', v_txt; END IF;
    INSERT INTO cierre_remitos(cierre_id, comprobante, punto_venta, numero, cliente_id, cliente_texto, importe)
      VALUES (v_id, v_txt, pv, nro, cliente_remito_resolver((x->>'cliente_id')::int, coalesce(nullif(trim(x->>'cliente'), ''), x->>'cliente_texto'), v_uid, x->>'cliente_texto'),
              nullif(left(trim(coalesce(x->>'cliente_texto', x->>'cliente')), 120), ''), ia_num(x->'importe'));
  END LOOP;

  -- tiradas: una por fila, controlando la numeración
  FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'tiradas', '[]')) LOOP
    IF ia_num(x->'importe') IS NULL THEN CONTINUE; END IF;
    v_txt := nullif(left(trim(x->>'comprobante'), 40), '');
    IF v_txt IS NULL THEN RAISE EXCEPTION 'Falta el número de una tirada'; END IF;
    SELECT cp.punto_venta, cp.numero INTO pv, nro FROM comprobante_partes(v_txt) cp;
    IF EXISTS (SELECT 1 FROM cierre_tiradas t2 JOIN cierres_turno c2 ON c2.id = t2.cierre_id
                WHERE c2.estado <> 'anulado' AND (t2.comprobante = v_txt OR (nro IS NOT NULL AND t2.punto_venta = pv AND t2.numero = nro))) THEN
      RAISE EXCEPTION 'La tirada % ya está cargada', v_txt; END IF;
    INSERT INTO cierre_tiradas(cierre_id, comprobante, punto_venta, numero, empleado, importe)
      VALUES (v_id, v_txt, pv, nro, nullif(left(trim(x->>'empleado'), 80), ''), abs(ia_num(x->'importe')));
  END LOOP;
  -- huecos: dentro del cierre y contra la última tirada cargada antes (mismo punto de venta)
  FOR x IN
    WITH t AS (SELECT punto_venta, numero, lag(numero) OVER (PARTITION BY punto_venta ORDER BY numero) ant
                 FROM cierre_tiradas WHERE cierre_id = v_id AND numero IS NOT NULL)
    SELECT jsonb_build_object('pv', punto_venta, 'd', ant + 1, 'h', numero - 1) FROM t WHERE ant IS NOT NULL AND numero - ant > 1
  LOOP
    v_alertas := v_alertas || jsonb_build_object('tipo', 'tiradas', 'msg', 'Falta' || CASE WHEN (x->>'d') = (x->>'h') THEN ' la tirada ' || (x->>'d')
      ELSE 'n las tiradas ' || (x->>'d') || ' a ' || (x->>'h') END || ' en la numeración del cierre');
  END LOOP;
  FOR x IN SELECT jsonb_build_object('pv', punto_venta, 'min', min(numero)) FROM cierre_tiradas WHERE cierre_id = v_id AND numero IS NOT NULL GROUP BY punto_venta LOOP
    SELECT max(t2.numero) INTO v_prev FROM cierre_tiradas t2 JOIN cierres_turno c2 ON c2.id = t2.cierre_id
     WHERE c2.estado <> 'anulado' AND c2.id <> v_id AND t2.punto_venta = (x->>'pv')::int AND t2.numero < (x->>'min')::int;
    IF v_prev IS NOT NULL AND (x->>'min')::int - v_prev > 1 THEN
      v_alertas := v_alertas || jsonb_build_object('tipo', 'tiradas', 'msg', 'Entre la última tirada cargada (' || v_prev || ') y la primera de este cierre (' ||
        (x->>'min') || ') faltan ' || ((x->>'min')::int - v_prev - 1) || ': puede faltar cargar un cierre');
    END IF;
  END LOOP;

  -- totalizadores: litros de cada producto según los surtidores contra los litros del cierre
  INSERT INTO cierre_totalizadores(cierre_id, surtidor, producto_id, producto_texto, inicial, final)
    SELECT DISTINCT ON ((e->>'surtidor')::int) v_id, (e->>'surtidor')::int,
           (SELECT id FROM productos_combustible WHERE id = (e->>'producto_id')::int), nullif(left(trim(e->>'producto_texto'), 40), ''),
           ia_num(e->'inicial'), ia_num(e->'final')
      FROM jsonb_array_elements(coalesce(p->'totalizadores', '[]')) e
     WHERE (e->>'surtidor') ~ '^\d+$' AND ia_num(e->'inicial') IS NOT NULL AND ia_num(e->'final') IS NOT NULL;
  FOR x IN
    SELECT jsonb_build_object('prod', pr.nombre, 'tot', t.lit, 'cierre', coalesce(cc.litros, 0))
      FROM (SELECT producto_id, sum(final - inicial) lit FROM cierre_totalizadores WHERE cierre_id = v_id AND producto_id IS NOT NULL GROUP BY 1) t
      JOIN productos_combustible pr ON pr.id = t.producto_id
      LEFT JOIN cierre_combustible cc ON cc.cierre_id = v_id AND cc.producto_id = t.producto_id
     WHERE abs(t.lit - coalesce(cc.litros, 0)) > 0.05
  LOOP
    v_alertas := v_alertas || jsonb_build_object('tipo', 'litros', 'msg', (x->>'prod') || ': los surtidores marcan ' ||
      num_ar((x->>'tot')::numeric) || ' L y el cierre dice ' || num_ar((x->>'cierre')::numeric) || ' L');
  END LOOP;

  UPDATE ia_lecturas SET confirmado_en = now() WHERE id = l.id;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'cierre_alta',
    jsonb_build_object('cierre', v_id, 'fecha', v_fecha, 'turno', v_turno, 'numero', v_num, 'sistema', CASE WHEN zs THEN 'zsystem' ELSE 'generico' END,
      'editado', jsonb_array_length(coalesce(p->'cambios', '[]')) > 0, 'alertas', v_alertas));
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'estado', v_estado, 'alertas', v_alertas, 'stock', stock_estado_json());
EXCEPTION
  WHEN raise_exception THEN RETURN jsonb_build_object('ok', false, 'error', coalesce(nullif(SQLERRM, ''), 'Revisá los datos'));
  WHEN unique_violation THEN RETURN jsonb_build_object('ok', false, 'error', 'Este cierre ya está cargado');
  WHEN invalid_text_representation OR numeric_value_out_of_range THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá los importes y cantidades');
END $f$;

-- ===================== seguimiento de playa: remitos por cliente, tiradas y gastos =====================
-- p: {desde, hasta}  (por defecto, el mes en curso)
CREATE OR REPLACE FUNCTION playa_seguimiento(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_desde date; v_hasta date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_desde := coalesce((p->>'desde')::date, date_trunc('month', hoy_ar())::date); v_hasta := coalesce((p->>'hasta')::date, hoy_ar());
  EXCEPTION WHEN others THEN v_desde := date_trunc('month', hoy_ar())::date; v_hasta := hoy_ar(); END;
  IF v_hasta < v_desde OR v_hasta - v_desde > 400 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta, 'auditor', (yo->>'puede_ver_auditoria')::boolean,
    -- remitos por cliente: lo del período y lo que queda sin cobrar (de cualquier fecha)
    'clientes', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('cliente_id', k.id, 'cliente', k.nombre,
          'remitos', x.cant, 'importe', x.imp, 'sin_cobrar', x.pend, 'mas_viejo', x.viejo) ORDER BY x.pend DESC, x.imp DESC), '[]')
        FROM clientes_remito k
        JOIN (SELECT r.cliente_id, count(*) FILTER (WHERE c.fecha BETWEEN v_desde AND v_hasta) cant,
                     coalesce(sum(r.importe) FILTER (WHERE c.fecha BETWEEN v_desde AND v_hasta), 0) imp,
                     coalesce(sum(r.importe) FILTER (WHERE r.cobrado_en IS NULL), 0) pend,
                     min(c.fecha) FILTER (WHERE r.cobrado_en IS NULL) viejo
                FROM cierre_remitos r JOIN cierres_turno c ON c.id = r.cierre_id WHERE c.estado <> 'anulado' GROUP BY 1) x ON x.cliente_id = k.id
       WHERE x.cant > 0 OR x.pend > 0),
    'remitos', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', c.fecha, 'turno', c.turno, 'cierre', c.numero_cierre, 'comprobante', r.comprobante,
          'cliente', k.nombre, 'importe', r.importe, 'cobrado_en', r.cobrado_en) ORDER BY c.fecha DESC, r.numero DESC), '[]')
        FROM cierre_remitos r JOIN cierres_turno c ON c.id = r.cierre_id JOIN clientes_remito k ON k.id = r.cliente_id
       WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta),
    -- tiradas por cierre (lo que el playero le entregó al encargado) y huecos en la numeración
    'tiradas', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', c.fecha, 'turno', c.turno, 'cierre', c.numero_cierre, 'empleados', c.empleados,
          'cantidad', t.cant, 'importe', t.imp, 'desde', t.d, 'hasta', t.h) ORDER BY c.fecha DESC, c.turno DESC), '[]')
        FROM cierres_turno c JOIN (SELECT cierre_id, count(*) cant, sum(importe) imp, min(comprobante) d, max(comprobante) h
                                     FROM cierre_tiradas GROUP BY 1) t ON t.cierre_id = c.id
       WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta),
    'tiradas_huecos', tiradas_huecos_json(v_desde, v_hasta),
    -- gastos pagados con la caja del turno, por concepto
    'gastos', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('concepto_id', k.id, 'concepto', coalesce(k.nombre, g.concepto), 'tipo', coalesce(k.tipo, 'sin_clasificar'),
          'rubro', k.rubro, 'cantidad', g.cant, 'importe', g.imp) ORDER BY g.imp DESC), '[]')
        FROM (SELECT g.concepto_id, min(g.concepto) concepto, count(*) cant, sum(g.importe) imp
                FROM cierre_gastos g JOIN cierres_turno c ON c.id = g.cierre_id
               WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta GROUP BY 1) g
        LEFT JOIN conceptos_gasto k ON k.id = g.concepto_id),
    'totales', (
      SELECT jsonb_build_object('cierres', count(*), 'bruto', coalesce(sum(total_ventas), 0), 'tiradas', coalesce(sum(total_tiradas), 0),
          'remitos', coalesce(sum(total_remitos), 0), 'gastos', coalesce(sum(total_gastos), 0), 'tarjetas', coalesce(sum(total_tarjetas), 0),
          'diferencia_caja', coalesce(sum(diferencia_caja), 0))
        FROM cierres_turno WHERE estado <> 'anulado' AND fecha BETWEEN v_desde AND v_hasta));
END $f$;

-- el auditor clasifica cada concepto de gasto (fijo / variable) y le pone rubro
CREATE OR REPLACE FUNCTION concepto_gasto_clasificar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Los conceptos de gasto los clasifica el auditor'); END IF;
  IF coalesce(p->>'tipo', '') NOT IN ('fijo','variable','sin_clasificar') THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí fijo o variable'); END IF;
  UPDATE conceptos_gasto SET tipo = p->>'tipo', rubro = CASE WHEN p ? 'rubro' THEN nullif(left(trim(p->>'rubro'), 60), '') ELSE rubro END
   WHERE id = (p->>'id')::int;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No encontramos el concepto'); END IF;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'concepto_gasto', p);
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION num_ar(numeric), txt_clave(text), comprobante_partes(text), cliente_remito_resolver(int, text, int, text), concepto_gasto_resolver(text),
  tiradas_huecos_json(date, date), cierre_json(cierres_turno, boolean), cargaia_inicio(text, jsonb), cierre_confirmar(text, jsonb),
  playa_seguimiento(text, jsonb), concepto_gasto_clasificar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cargaia_inicio(text, jsonb), cierre_confirmar(text, jsonb), playa_seguimiento(text, jsonb),
  concepto_gasto_clasificar(text, jsonb) TO portal_api;

COMMIT;
