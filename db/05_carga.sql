-- CPN² · El Portal de Cafayate · módulo de carga de datos (operarios) y parámetros del auditor
-- Migración aditiva: crea tablas y columnas nuevas, no borra nada. Se corre como portal_owner.
-- La API (portal_api) solo ejecuta funciones; todas reciben el token de sesión y controlan el permiso adentro.
-- Fecha de "hoy": hora de Argentina (la base está en GMT).

BEGIN;

-- ===================== parámetros generales =====================
CREATE TABLE IF NOT EXISTS parametros_carga (
  clave text PRIMARY KEY,
  valor jsonb NOT NULL,
  descripcion text,
  actualizado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now()
);
INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('dias_retroactivos', '7',        'Hasta cuántos días para atrás puede cargar un operario'),
  ('horas_edicion',     '24',       'Horas que tiene el operario para anular su propia carga'),
  ('revision',          '"alertas"','Qué cargas quedan pendientes de revisión: todas, alertas o ninguna'),
  ('medios_pago',       '["Efectivo","Transferencia","Tarjeta de débito","Tarjeta de crédito","QR / Mercado Pago","Cheque","Cuenta corriente"]', 'Medios de pago que se ofrecen en el formulario'),
  ('turnos',            '["Turno 1 (mañana)","Turno 2 (tarde)","Turno 3 (noche)"]', 'Turnos de la playa')
ON CONFLICT (clave) DO NOTHING;

-- ===================== fuentes (cajas / bancos) =====================
ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS tipo text NOT NULL DEFAULT 'caja';
ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS centro text NOT NULL DEFAULT 'General';
ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS activo boolean NOT NULL DEFAULT true;
ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS solo_auditor boolean NOT NULL DEFAULT false;
DO $$ BEGIN
  ALTER TABLE fuentes ADD CONSTRAINT fuentes_tipo_chk CHECK (tipo IN ('caja','banco','billetera'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
UPDATE fuentes SET centro = 'Refishop' WHERE nombre = 'Caja Base Refishop' AND centro = 'General';
UPDATE fuentes SET centro = 'Playa' WHERE nombre IN ('Caja Base Emi','Caja Base Vivi') AND centro = 'General';
INSERT INTO fuentes(nombre, tipo, centro, solo_auditor) VALUES ('Extracto Bancario', 'banco', 'General', true)
ON CONFLICT (nombre) DO NOTHING;

-- ===================== catálogo de conceptos (parámetros para la toma de decisión) =====================
CREATE TABLE IF NOT EXISTS conceptos_carga (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,                         -- se guarda como movimientos.imputacion
  tipo text NOT NULL CHECK (tipo IN ('ingreso','egreso','interno')),
  categoria text NOT NULL,                             -- se guarda como movimientos.categoria
  linea_cf text,                                       -- línea del cash flow donde suma
  comportamiento text NOT NULL DEFAULT 'variable'
    CHECK (comportamiento IN ('fijo','variable','semivariable','no_aplica')),
  naturaleza text NOT NULL DEFAULT 'operativo'
    CHECK (naturaleza IN ('operativo','administrativo','comercial','financiero','impositivo','inversion','interno')),
  frecuencia text NOT NULL DEFAULT 'eventual'
    CHECK (frecuencia IN ('diaria','semanal','quincenal','mensual','bimestral','anual','eventual')),
  centro text NOT NULL DEFAULT 'General' CHECK (centro IN ('Playa','Refishop','Administración','General')),
  controlable boolean NOT NULL DEFAULT true,           -- ¿la gestión puede reducirlo?
  dia_vencimiento int CHECK (dia_vencimiento BETWEEN 1 AND 31),
  monto_referencia numeric(16,2) CHECK (monto_referencia >= 0),  -- lo esperado por mes (presupuesto)
  tope_alerta numeric(16,2) CHECK (tope_alerta > 0),   -- una carga mayor a esto queda marcada
  pide_comprobante boolean NOT NULL DEFAULT false,
  pide_observacion boolean NOT NULL DEFAULT false,
  pide_turno boolean NOT NULL DEFAULT false,
  quien_carga text NOT NULL DEFAULT 'operario' CHECK (quien_carga IN ('operario','auditor')),
  fuente_id int REFERENCES fuentes(id),                -- caja sugerida
  ayuda text,                                          -- texto que ve el operario
  orden int NOT NULL DEFAULT 100,
  activo boolean NOT NULL DEFAULT true,
  actualizado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now()
);

-- Semilla armada con lo que hoy tienen las planillas (imputaciones de las cajas y conceptos mensuales).
-- Son valores iniciales: el auditor los ajusta desde el panel.
INSERT INTO conceptos_carga(nombre, tipo, categoria, linea_cf, comportamiento, naturaleza, frecuencia, centro,
  controlable, dia_vencimiento, monto_referencia, pide_comprobante, pide_observacion, pide_turno, quien_carga, ayuda, orden) VALUES
 -- ingresos
 ('VENTAS TURNO 1','ingreso','VENTAS COMBUSTIBLES','Ventas en efectivo','no_aplica','comercial','diaria','Playa',false,NULL,NULL,false,false,false,'operario','Efectivo rendido al cierre del turno mañana',10),
 ('VENTAS TURNO 2','ingreso','VENTAS COMBUSTIBLES','Ventas en efectivo','no_aplica','comercial','diaria','Playa',false,NULL,NULL,false,false,false,'operario','Efectivo rendido al cierre del turno tarde',11),
 ('VENTAS TURNO 3','ingreso','VENTAS COMBUSTIBLES','Ventas en efectivo','no_aplica','comercial','diaria','Playa',false,NULL,NULL,false,false,false,'operario','Efectivo rendido al cierre del turno noche',12),
 ('VENTAS REFISHOP','ingreso','OTRAS VENTAS','Ventas tienda/lubricantes','no_aplica','comercial','diaria','Refishop',false,NULL,NULL,false,false,false,'operario','Efectivo de la tienda al cierre del día',13),
 ('VENTA LUBRICANTES','ingreso','OTRAS VENTAS','Ventas tienda/lubricantes','no_aplica','comercial','eventual','Playa',false,NULL,NULL,false,false,false,'operario',NULL,14),
 ('OTROS INGRESOS','ingreso','OTROS INGRESOS','Otros ingresos','no_aplica','comercial','eventual','General',false,NULL,NULL,false,true,false,'operario','Explicá en la observación de qué es',19),
 -- compras / costo de venta
 ('COMPRA COMBUSTIBLE','egreso','COMPRA COMBUSTIBLE','Compra combustible','variable','operativo','semanal','Playa',true,NULL,NULL,true,false,false,'operario','Pago a Refinor / SSR. Cargá el número de remito o factura',20),
 ('INSUMOS REFISHOP','egreso','OTRAS COMPRAS','Compra tienda/lubricantes','variable','operativo','diaria','Refishop',true,NULL,NULL,false,false,false,'operario','Mercadería para la tienda',21),
 ('COMPRA GARRAFAS','egreso','OTRAS COMPRAS','Compra tienda/lubricantes','variable','operativo','semanal','Playa',true,NULL,NULL,false,false,false,'operario',NULL,22),
 ('COMPRA HIELO','egreso','OTRAS COMPRAS','Compra tienda/lubricantes','variable','operativo','eventual','Refishop',true,NULL,NULL,false,false,false,'operario',NULL,23),
 ('COMPRA LEÑA','egreso','OTRAS COMPRAS','Compra tienda/lubricantes','variable','operativo','eventual','Refishop',true,NULL,NULL,false,false,false,'operario',NULL,24),
 ('COMPRA LUBRICANTES','egreso','OTRAS COMPRAS','Compra tienda/lubricantes','variable','operativo','eventual','Playa',true,NULL,NULL,true,false,false,'operario',NULL,25),
 ('FLETE','egreso','FLETE','Flete','variable','operativo','eventual','Playa',true,NULL,NULL,true,false,false,'operario',NULL,26),
 -- personal
 ('SALARIO OPER','egreso','SALARIOS','Sueldos + Cargas Sociales','fijo','operativo','semanal','Playa',false,NULL,NULL,false,true,false,'operario','Pago o adelanto a playeros: poné el nombre en la observación',30),
 ('SALARIO ADM','egreso','SALARIOS','Sueldos + Cargas Sociales','fijo','administrativo','quincenal','Administración',false,NULL,NULL,false,true,false,'operario','Poné el nombre en la observación',31),
 ('CARGAS SOCIALES (F.931)','egreso','SALARIOS','Sueldos + Cargas Sociales','fijo','administrativo','mensual','Administración',false,10,NULL,true,false,false,'auditor',NULL,32),
 -- servicios y estructura
 ('LUZ','egreso','SERVICIOS','Servicios (luz,agua,teléfono)','semivariable','operativo','mensual','General',true,10,1932000,true,false,false,'operario',NULL,40),
 ('INTERNET','egreso','SERVICIOS','Servicios (luz,agua,teléfono)','fijo','administrativo','mensual','General',false,12,92000,true,false,false,'operario',NULL,41),
 ('SISTEMA','egreso','OTROS','Varios','fijo','administrativo','mensual','Administración',false,5,223246,true,false,false,'operario','Abono del sistema de gestión',42),
 ('HIGIENE Y SEGURIDAD','egreso','OTROS','Varios','fijo','administrativo','mensual','General',false,10,189000,true,false,false,'operario',NULL,43),
 ('SEGURO','egreso','SEGURO','Seguro','fijo','administrativo','mensual','General',false,15,104307,true,false,false,'auditor',NULL,44),
 ('HONORARIOS','egreso','HONORARIOS','Honorarios','fijo','administrativo','mensual','Administración',false,10,1405000,true,false,false,'auditor',NULL,45),
 ('MANTENIMIENTO','egreso','MANTENIMIENTO','Mantenimiento','variable','operativo','eventual','General',true,NULL,NULL,true,true,false,'operario','Qué se arregló y quién lo hizo',46),
 ('LIBRERÍA','egreso','OTROS','Varios','variable','administrativo','eventual','Administración',true,NULL,NULL,false,false,false,'operario',NULL,47),
 ('VARIOS','egreso','OTROS','Varios','variable','operativo','eventual','General',true,NULL,NULL,false,true,false,'operario','Explicá siempre en qué se gastó',48),
 ('VENTAS PROFE','egreso','VENTAS PROFE','Varios','variable','comercial','eventual','Playa',true,NULL,NULL,false,true,false,'operario','Concepto heredado de la planilla: el auditor tiene que definir su tratamiento',49),
 -- impuestos
 ('IMPUESTOS EN PAYWAY','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','Refishop',false,NULL,NULL,false,false,false,'operario',NULL,50),
 ('IVA','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','General',false,20,NULL,true,false,false,'auditor',NULL,51),
 ('AFIP','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','General',false,20,NULL,true,false,false,'auditor',NULL,52),
 ('IIBB SIRCREB','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','General',true,NULL,NULL,false,false,false,'auditor','Retenciones bancarias de IIBB',53),
 ('IIBB TUCUMÁN','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','General',true,NULL,NULL,false,false,false,'auditor',NULL,54),
 ('IMP. LEY 25413','egreso','IMPUESTOS','Impuestos','variable','impositivo','mensual','General',false,NULL,NULL,false,false,false,'auditor','Impuesto a los débitos y créditos bancarios',55),
 -- bancos y financiamiento
 ('COMISIÓN BANCARIA','egreso','GASTOS BANCARIOS','Gastos bancarios','variable','financiero','mensual','General',true,NULL,NULL,false,false,false,'auditor',NULL,60),
 ('MANTENIMIENTO CTA','egreso','GASTOS BANCARIOS','Gastos bancarios','fijo','financiero','mensual','General',true,NULL,NULL,false,false,false,'auditor',NULL,61),
 ('ACUERDO CC','egreso','GASTOS BANCARIOS','Gastos bancarios','semivariable','financiero','mensual','General',true,NULL,NULL,false,false,false,'auditor','Intereses del acuerdo en cuenta corriente',62),
 ('CUOTA PRÉSTAMO','egreso','PRÉSTAMOS','Pago préstamo BANCARIO','fijo','financiero','mensual','General',false,10,NULL,false,false,false,'auditor',NULL,63),
 ('DEVOLUCIÓN A SOCIO','egreso','DEVOLUCIÓN A SOCIO','Aportes / Retiros socios','no_aplica','financiero','eventual','General',false,NULL,NULL,false,true,false,'operario','A qué socio y por qué',64),
 -- inversiones
 ('PROYECTO DE INVERSIÓN','egreso','PROYECTO','Proyecto de Inversión','no_aplica','inversion','eventual','General',true,NULL,NULL,true,true,false,'operario',NULL,70),
 ('CAMBIO DE IMAGEN REFIPLUS','egreso','CAMBIO DE IMAGEN REFIPLUS','Cambio de Imagen REFIPLUS','no_aplica','inversion','eventual','General',true,NULL,NULL,true,false,false,'operario',NULL,71),
 -- movimientos de caja (no son ingreso ni gasto)
 ('DEPÓSITO','interno','NO USAR',NULL,'no_aplica','interno','diaria','General',false,NULL,NULL,true,false,false,'operario','Efectivo que se deposita en el banco. Cargá el número de boleta',80),
 ('TRANSFERENCIA ENTRE CAJAS','interno','NO USAR',NULL,'no_aplica','interno','eventual','General',false,NULL,NULL,false,true,false,'operario','Pase de efectivo de una caja a otra: indicá a qué caja',81)
ON CONFLICT (nombre) DO NOTHING;

-- ===================== movimientos: datos de la carga =====================
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS concepto_id int REFERENCES conceptos_carga(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS medio_pago text;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS turno text;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS comprobante text;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS observacion text;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS periodo date;           -- mes al que corresponde (devengado)
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS origen text NOT NULL DEFAULT 'importado';   -- importado / carga
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS estado text NOT NULL DEFAULT 'aprobado';
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS alertas jsonb;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS revisado_por int REFERENCES usuarios(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS revisado_en timestamptz;
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS nota_revision text;
DO $$ BEGIN
  ALTER TABLE movimientos ADD CONSTRAINT movimientos_estado_chk CHECK (estado IN ('pendiente','aprobado','observado','anulado'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE INDEX IF NOT EXISTS movimientos_concepto_idx ON movimientos(concepto_id);
CREATE INDEX IF NOT EXISTS movimientos_estado_idx ON movimientos(estado) WHERE estado <> 'aprobado';

-- vincular lo ya importado con el catálogo
UPDATE movimientos m SET concepto_id = c.id FROM conceptos_carga c
 WHERE m.concepto_id IS NULL AND m.imputacion = c.nombre AND m.categoria = c.categoria;
UPDATE movimientos m SET concepto_id = (SELECT id FROM conceptos_carga WHERE nombre = 'TRANSFERENCIA ENTRE CAJAS')
 WHERE m.concepto_id IS NULL AND m.imputacion = 'NO USAR' AND m.categoria = 'NO USAR';
UPDATE movimientos SET periodo = date_trunc('month', fecha)::date WHERE periodo IS NULL;

-- ===================== utilidades =====================
CREATE OR REPLACE FUNCTION hoy_ar() RETURNS date LANGUAGE sql STABLE
AS $f$ SELECT (now() AT TIME ZONE 'America/Argentina/Salta')::date $f$;

CREATE OR REPLACE FUNCTION param(p_clave text) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$ SELECT valor FROM parametros_carga WHERE clave = p_clave $f$;

-- sesión válida y lista para trabajar (sin cambio de clave pendiente); NULL si no
CREATE OR REPLACE FUNCTION sesion_ok(p_token text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := auth_sesion(p_token);
  IF yo IS NULL OR (yo->>'debe_cambiar_pass')::boolean THEN RETURN NULL; END IF;
  RETURN yo;
END $f$;

CREATE OR REPLACE FUNCTION mov_json(m movimientos) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT jsonb_build_object('id', m.id, 'fecha', m.fecha, 'concepto', m.concepto, 'importe', m.importe,
    'imputacion', m.imputacion, 'categoria', m.categoria, 'concepto_id', m.concepto_id,
    'fuente_id', m.fuente_id, 'fuente', (SELECT nombre FROM fuentes WHERE id = m.fuente_id),
    'medio_pago', m.medio_pago, 'turno', m.turno, 'comprobante', m.comprobante, 'observacion', m.observacion,
    'periodo', to_char(m.periodo, 'YYYY-MM'), 'origen', m.origen, 'estado', m.estado, 'alertas', m.alertas,
    'creado_en', m.creado_en, 'cargado_por', m.cargado_por, 'cargado_por_nombre', (SELECT nombre FROM usuarios WHERE id = m.cargado_por),
    'revisado_por_nombre', (SELECT nombre FROM usuarios WHERE id = m.revisado_por), 'revisado_en', m.revisado_en,
    'nota_revision', m.nota_revision,
    'tipo', c.tipo, 'comportamiento', c.comportamiento, 'naturaleza', c.naturaleza, 'centro', c.centro, 'frecuencia', c.frecuencia)
  FROM (SELECT 1) x LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
$f$;

-- ===================== carga: datos para armar el formulario =====================
CREATE OR REPLACE FUNCTION carga_inicio(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  RETURN jsonb_build_object('ok', true, 'usuario', yo, 'hoy', hoy_ar(), 'auditor', aud,
    'conceptos', (SELECT coalesce(jsonb_agg(to_jsonb(c) - 'actualizado_por' - 'actualizado_en' ORDER BY c.orden, c.nombre), '[]')
                  FROM conceptos_carga c WHERE (c.activo AND (aud OR c.quien_carga = 'operario')) OR (aud AND coalesce((p->>'todos')::boolean, false))),
    'fuentes', (SELECT coalesce(jsonb_agg(to_jsonb(f) ORDER BY f.id), '[]') FROM fuentes f
                WHERE (f.activo AND (aud OR NOT f.solo_auditor)) OR (aud AND coalesce((p->>'todos')::boolean, false))),
    'parametros', (SELECT jsonb_object_agg(clave, valor) FROM parametros_carga),
    'parametros_desc', (SELECT jsonb_object_agg(clave, descripcion) FROM parametros_carga));
END $f$;

-- ===================== carga: guardar un movimiento =====================
CREATE OR REPLACE FUNCTION carga_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; c conceptos_carga; f fuentes; v_fecha date; v_imp numeric; v_periodo date;
  v_alertas jsonb := '[]'; v_estado text; v_id bigint; v_rev text; v_dias int; v_mes numeric; v_obs text; v_comp text;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;

  SELECT * INTO c FROM conceptos_carga WHERE id = (p->>'concepto_id')::int AND activo;
  IF NOT FOUND OR (c.quien_carga = 'auditor' AND NOT aud) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí un concepto válido'); END IF;
  SELECT * INTO f FROM fuentes WHERE id = (p->>'fuente_id')::int AND activo;
  IF NOT FOUND OR (f.solo_auditor AND NOT aud) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí la caja'); END IF;

  BEGIN v_fecha := (p->>'fecha')::date; v_imp := round((p->>'importe')::numeric, 2);
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha y el importe'); END;
  IF v_fecha IS NULL OR v_imp IS NULL OR v_imp <= 0 OR v_imp > 9999999999 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'El importe tiene que ser mayor a cero'); END IF;
  IF v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'No se puede cargar con fecha futura'); END IF;
  v_dias := coalesce((param('dias_retroactivos'))::text::int, 7);
  IF NOT aud AND v_fecha < hoy_ar() - v_dias THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Solo podés cargar hasta ' || v_dias || ' días para atrás. Pedile al auditor que lo cargue.');
  END IF;

  v_obs := nullif(trim(left(p->>'observacion', 500)), '');
  v_comp := nullif(trim(left(p->>'comprobante', 60)), '');
  IF c.pide_observacion AND v_obs IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Este concepto pide una observación'); END IF;
  IF c.pide_comprobante AND v_comp IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Este concepto pide el número de comprobante'); END IF;
  IF c.pide_turno AND nullif(p->>'turno', '') IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el turno'); END IF;

  BEGIN v_periodo := coalesce(to_date(nullif(p->>'periodo', ''), 'YYYY-MM'), date_trunc('month', v_fecha)::date);
  EXCEPTION WHEN others THEN v_periodo := date_trunc('month', v_fecha)::date; END;

  -- alertas para el auditor
  IF c.tope_alerta IS NOT NULL AND v_imp > c.tope_alerta THEN
    v_alertas := v_alertas || jsonb_build_object('tipo', 'tope', 'msg', 'Supera el tope de ' || to_char(c.tope_alerta, 'FM999G999G999G990'));
  END IF;
  IF c.monto_referencia IS NOT NULL AND c.frecuencia IN ('mensual','bimestral','anual') THEN
    SELECT coalesce(sum(abs(importe)), 0) INTO v_mes FROM movimientos
     WHERE concepto_id = c.id AND periodo = v_periodo AND estado <> 'anulado';
    IF v_mes + v_imp > c.monto_referencia * 1.2 THEN
      v_alertas := v_alertas || jsonb_build_object('tipo', 'referencia', 'msg', 'En el mes supera en más de 20% el monto de referencia');
    END IF;
  END IF;
  IF c.frecuencia IN ('mensual','bimestral','anual') AND EXISTS (SELECT 1 FROM movimientos
       WHERE concepto_id = c.id AND periodo = v_periodo AND estado <> 'anulado') THEN
    v_alertas := v_alertas || jsonb_build_object('tipo', 'duplicado', 'msg', 'Ya había una carga de este concepto para ese mes');
  END IF;
  IF v_fecha < hoy_ar() - 1 THEN
    v_alertas := v_alertas || jsonb_build_object('tipo', 'atrasada', 'msg', 'Cargada ' || (hoy_ar() - v_fecha) || ' días después');
  END IF;

  v_rev := coalesce(param('revision') #>> '{}', 'alertas');
  v_estado := CASE WHEN aud THEN 'aprobado'
                   WHEN v_rev = 'todas' THEN 'pendiente'
                   WHEN v_rev = 'alertas' AND jsonb_array_length(v_alertas) > 0 THEN 'pendiente'
                   ELSE 'aprobado' END;

  INSERT INTO movimientos(fecha, concepto, importe, imputacion, categoria, fuente_id, cargado_por, concepto_id,
      medio_pago, turno, comprobante, observacion, periodo, origen, estado, alertas)
  VALUES (v_fecha, coalesce(v_obs, initcap(lower(c.nombre))),
      CASE WHEN c.tipo = 'ingreso' THEN v_imp ELSE -v_imp END,
      c.nombre, c.categoria, f.id, (yo->>'id')::int, c.id,
      nullif(left(p->>'medio_pago', 40), ''), nullif(left(p->>'turno', 40), ''), v_comp, v_obs, v_periodo, 'carga', v_estado,
      CASE WHEN jsonb_array_length(v_alertas) > 0 THEN v_alertas END)
  RETURNING id INTO v_id;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'carga_alta', jsonb_build_object('mov', v_id, 'concepto', c.nombre, 'importe', v_imp));
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'estado', v_estado, 'alertas', v_alertas);
END $f$;

-- ===================== carga: listado =====================
-- operario: solo lo suyo. auditor: todo, con filtros (estado, usuario, fuente, concepto, origen).
CREATE OR REPLACE FUNCTION carga_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_desde date; v_hasta date; v_horas int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  BEGIN v_desde := coalesce((p->>'desde')::date, hoy_ar()); v_hasta := coalesce((p->>'hasta')::date, greatest(v_desde, hoy_ar()));
  EXCEPTION WHEN others THEN v_desde := hoy_ar(); v_hasta := hoy_ar(); END;
  IF v_hasta - v_desde > 400 THEN v_desde := v_hasta - 400; END IF;
  v_horas := coalesce((param('horas_edicion'))::text::int, 24);
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta, 'horas_edicion', v_horas,
    'movimientos', (SELECT coalesce(jsonb_agg(mov_json(m) ||
        jsonb_build_object('puede_anular', m.estado <> 'anulado' AND (aud OR (m.cargado_por = (yo->>'id')::int
          AND m.origen = 'carga' AND (m.estado = 'observado' OR (m.revisado_por IS NULL
          AND m.creado_en > now() - make_interval(hours => v_horas))))))
        ORDER BY m.fecha DESC, m.id DESC), '[]')
      FROM (SELECT * FROM movimientos m
        WHERE m.fecha BETWEEN v_desde AND v_hasta
          AND (aud OR m.cargado_por = (yo->>'id')::int)
          AND (NOT aud OR p->>'estado' IS NULL OR m.estado = p->>'estado')
          AND (p->>'fuente_id' IS NULL OR m.fuente_id = (p->>'fuente_id')::int)
          AND (p->>'concepto_id' IS NULL OR m.concepto_id = (p->>'concepto_id')::int)
          AND (p->>'usuario_id' IS NULL OR m.cargado_por = (p->>'usuario_id')::int)
          AND (p->>'origen' IS NULL OR m.origen = p->>'origen')
        ORDER BY m.fecha DESC, m.id DESC LIMIT 1500) m));
END $f$;

-- ===================== carga: anular (operario: lo propio, dentro del plazo y sin revisar) =====================
CREATE OR REPLACE FUNCTION carga_anular(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; m movimientos; v_horas int; v_motivo text := nullif(trim(left(p->>'motivo', 300)), '');
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO m FROM movimientos WHERE id = (p->>'id')::bigint;
  IF NOT FOUND OR m.estado = 'anulado' THEN RETURN jsonb_build_object('ok', false, 'error', 'No existe o ya está anulado'); END IF;
  v_horas := coalesce((param('horas_edicion'))::text::int, 24);
  IF NOT aud AND NOT (m.cargado_por = (yo->>'id')::int AND m.origen = 'carga' AND (m.estado = 'observado'
                      OR (m.revisado_por IS NULL AND m.creado_en > now() - make_interval(hours => v_horas)))) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ya no se puede anular. Pedíselo al auditor.');
  END IF;
  IF v_motivo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Indicá el motivo'); END IF;
  UPDATE movimientos SET estado = 'anulado', nota_revision = v_motivo, revisado_por = (yo->>'id')::int, revisado_en = now()
   WHERE id = m.id;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'carga_anulada', jsonb_build_object('mov', m.id, 'motivo', v_motivo, 'importe', m.importe));
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== auditor: revisar cargas =====================
CREATE OR REPLACE FUNCTION carga_revisar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_estado text := p->>'estado'; v_n int; v_ids bigint[];
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF v_estado NOT IN ('aprobado','observado','pendiente') THEN RETURN jsonb_build_object('ok', false, 'error', 'Estado inválido'); END IF;
  IF v_estado = 'observado' AND nullif(trim(p->>'nota'), '') IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Escribí qué hay que corregir'); END IF;
  SELECT array_agg(x::bigint) INTO v_ids FROM jsonb_array_elements_text(coalesce(p->'ids', jsonb_build_array(p->'id'))) x;
  UPDATE movimientos SET estado = v_estado, revisado_por = (yo->>'id')::int, revisado_en = now(),
         nota_revision = coalesce(nullif(trim(left(p->>'nota', 300)), ''), nota_revision)
   WHERE id = ANY(v_ids) AND estado <> 'anulado';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'carga_revision', jsonb_build_object('ids', to_jsonb(v_ids), 'estado', v_estado));
  RETURN jsonb_build_object('ok', true, 'actualizados', v_n);
END $f$;

-- ===================== cumplimiento y tablero de decisión del mes =====================
CREATE OR REPLACE FUNCTION carga_resumen(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_ini date; v_fin date; v_hoy date := hoy_ar(); v_hasta date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  BEGIN v_ini := make_date((p->>'anio')::int, (p->>'mes')::int, 1);
  EXCEPTION WHEN others THEN v_ini := date_trunc('month', v_hoy)::date; END;
  IF v_ini IS NULL THEN v_ini := date_trunc('month', v_hoy)::date; END IF;
  v_fin := (v_ini + interval '1 month - 1 day')::date;
  v_hasta := least(v_fin, v_hoy);

  RETURN jsonb_build_object('ok', true, 'desde', v_ini, 'hasta', v_fin, 'hoy', v_hoy,
    -- conceptos de frecuencia mensual o mayor: ¿se cargó? ¿vence?
    'periodicos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'nombre', c.nombre, 'tipo', c.tipo,
          'frecuencia', c.frecuencia, 'dia_vencimiento', c.dia_vencimiento, 'monto_referencia', c.monto_referencia,
          'quien_carga', c.quien_carga, 'comportamiento', c.comportamiento,
          'cargado', coalesce(s.total, 0), 'cargas', coalesce(s.n, 0), 'ultima', s.ultima,
          'vence', CASE WHEN c.dia_vencimiento IS NOT NULL THEN make_date(extract(year FROM v_ini)::int, extract(month FROM v_ini)::int,
                     least(c.dia_vencimiento, extract(day FROM v_fin)::int)) END)
          ORDER BY c.dia_vencimiento NULLS LAST, c.orden), '[]')
        FROM conceptos_carga c
        LEFT JOIN LATERAL (SELECT sum(abs(importe)) total, count(*) n, max(fecha) ultima FROM movimientos m
                           WHERE m.concepto_id = c.id AND m.periodo = v_ini AND m.estado <> 'anulado') s ON true
        WHERE c.activo AND c.frecuencia IN ('mensual','quincenal','bimestral','anual') AND (aud OR c.quien_carga = 'operario')),
    -- conceptos diarios: qué días tienen carga
    'diarios', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'nombre', c.nombre, 'centro', c.centro,
          'dias', (SELECT coalesce(jsonb_object_agg(extract(day FROM d.fecha)::int, d.total), '{}') FROM
                    (SELECT fecha, sum(importe) total FROM movimientos m WHERE m.concepto_id = c.id AND m.estado <> 'anulado'
                       AND m.fecha BETWEEN v_ini AND v_fin GROUP BY fecha) d))
          ORDER BY c.orden), '[]')
        FROM conceptos_carga c WHERE c.activo AND c.frecuencia = 'diaria' AND (aud OR c.quien_carga = 'operario')),
    'dias_mes', extract(day FROM v_fin)::int,
    'dias_transcurridos', CASE WHEN v_hasta < v_ini THEN 0 ELSE (v_hasta - v_ini + 1) END,
    -- lo que sigue es solo para el auditor (análisis para la toma de decisión)
    'analisis', CASE WHEN aud THEN jsonb_build_object(
      'por_comportamiento', (SELECT coalesce(jsonb_object_agg(k, v), '{}') FROM (SELECT coalesce(c.comportamiento, 'sin_clasificar') k, sum(-m.importe) v
          FROM movimientos m LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND m.importe < 0 AND coalesce(c.tipo, 'egreso') = 'egreso'
            AND m.categoria IS DISTINCT FROM 'NO USAR' GROUP BY 1) x),
      'por_naturaleza', (SELECT coalesce(jsonb_object_agg(k, v), '{}') FROM (SELECT coalesce(c.naturaleza, 'sin_clasificar') k, sum(-m.importe) v
          FROM movimientos m LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND m.importe < 0 AND coalesce(c.tipo, 'egreso') = 'egreso'
            AND m.categoria IS DISTINCT FROM 'NO USAR' GROUP BY 1) x),
      'por_centro', (SELECT coalesce(jsonb_object_agg(k, v), '{}') FROM (SELECT coalesce(c.centro, 'sin_clasificar') k,
            jsonb_build_object('ingresos', sum(m.importe) FILTER (WHERE c.tipo = 'ingreso'), 'egresos', sum(-m.importe) FILTER (WHERE c.tipo = 'egreso')) v
          FROM movimientos m LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND c.tipo IN ('ingreso','egreso') GROUP BY 1) x),
      'controlable', (SELECT jsonb_build_object('si', coalesce(sum(-m.importe) FILTER (WHERE c.controlable), 0),
                                                'no', coalesce(sum(-m.importe) FILTER (WHERE NOT c.controlable), 0))
          FROM movimientos m JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND c.tipo = 'egreso'),
      'ingresos', (SELECT coalesce(sum(m.importe), 0) FROM movimientos m JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND c.tipo = 'ingreso'),
      'por_concepto', (SELECT coalesce(jsonb_agg(x ORDER BY (x->>'total')::numeric DESC), '[]') FROM (
          SELECT jsonb_build_object('id', c.id, 'nombre', c.nombre, 'tipo', c.tipo, 'comportamiento', c.comportamiento,
            'naturaleza', c.naturaleza, 'centro', c.centro, 'frecuencia', c.frecuencia, 'controlable', c.controlable,
            'monto_referencia', c.monto_referencia, 'total', sum(abs(m.importe)), 'n', count(*)) x
          FROM movimientos m JOIN conceptos_carga c ON c.id = m.concepto_id
          WHERE m.fecha BETWEEN v_ini AND v_fin AND m.estado <> 'anulado' AND c.tipo <> 'interno' GROUP BY c.id) y),
      'por_usuario', (SELECT coalesce(jsonb_agg(jsonb_build_object('nombre', u.nombre, 'n', x.n, 'ultima', x.ultima) ORDER BY x.n DESC), '[]')
          FROM (SELECT cargado_por, count(*) n, max(creado_en) ultima FROM movimientos
                WHERE origen = 'carga' AND fecha BETWEEN v_ini AND v_fin AND estado <> 'anulado' GROUP BY 1) x
          JOIN usuarios u ON u.id = x.cargado_por),
      'estados', (SELECT coalesce(jsonb_object_agg(estado, n), '{}') FROM (SELECT estado, count(*) n FROM movimientos
          WHERE origen = 'carga' AND fecha BETWEEN v_ini AND v_fin GROUP BY 1) x),
      'pendientes_total', (SELECT count(*) FROM movimientos WHERE estado IN ('pendiente','observado'))
    ) END);
END $f$;

-- ===================== auditor: parámetros =====================
CREATE OR REPLACE FUNCTION param_concepto_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_id int := nullif(p->>'id', '')::int; v_nombre text := upper(trim(p->>'nombre'));
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF coalesce(v_nombre, '') = '' OR length(v_nombre) > 60 THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné un nombre (hasta 60 letras)'); END IF;
  IF coalesce(trim(p->>'categoria'), '') = '' THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné la categoría'); END IF;
  IF EXISTS (SELECT 1 FROM conceptos_carga WHERE nombre = v_nombre AND id IS DISTINCT FROM v_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ya existe un concepto con ese nombre'); END IF;
  BEGIN
    IF v_id IS NULL THEN
      INSERT INTO conceptos_carga(nombre, tipo, categoria) VALUES (v_nombre, p->>'tipo', upper(trim(p->>'categoria'))) RETURNING id INTO v_id;
    END IF;
    UPDATE conceptos_carga SET
      nombre = v_nombre, tipo = p->>'tipo', categoria = upper(trim(p->>'categoria')),
      linea_cf = nullif(trim(p->>'linea_cf'), ''),
      comportamiento = coalesce(p->>'comportamiento', comportamiento), naturaleza = coalesce(p->>'naturaleza', naturaleza),
      frecuencia = coalesce(p->>'frecuencia', frecuencia), centro = coalesce(p->>'centro', centro),
      controlable = coalesce((p->>'controlable')::boolean, controlable),
      dia_vencimiento = nullif(p->>'dia_vencimiento', '')::int,
      monto_referencia = nullif(p->>'monto_referencia', '')::numeric,
      tope_alerta = nullif(p->>'tope_alerta', '')::numeric,
      pide_comprobante = coalesce((p->>'pide_comprobante')::boolean, false),
      pide_observacion = coalesce((p->>'pide_observacion')::boolean, false),
      pide_turno = coalesce((p->>'pide_turno')::boolean, false),
      quien_carga = coalesce(p->>'quien_carga', quien_carga),
      fuente_id = nullif(p->>'fuente_id', '')::int,
      ayuda = nullif(trim(left(p->>'ayuda', 200)), ''),
      orden = coalesce(nullif(p->>'orden', '')::int, orden),
      activo = coalesce((p->>'activo')::boolean, activo),
      actualizado_por = (yo->>'id')::int, actualizado_en = now()
    WHERE id = v_id;
  EXCEPTION WHEN check_violation OR invalid_text_representation OR foreign_key_violation OR not_null_violation THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Revisá los valores: alguno no es válido');
  END;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'param_concepto', jsonb_build_object('id', v_id, 'nombre', v_nombre));
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

CREATE OR REPLACE FUNCTION param_fuente_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_id int := nullif(p->>'id', '')::int; v_nombre text := trim(p->>'nombre');
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF coalesce(v_nombre, '') = '' OR length(v_nombre) > 60 THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné un nombre'); END IF;
  IF EXISTS (SELECT 1 FROM fuentes WHERE nombre = v_nombre AND id IS DISTINCT FROM v_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ya existe una caja con ese nombre'); END IF;
  BEGIN
    IF v_id IS NULL THEN INSERT INTO fuentes(nombre) VALUES (v_nombre) RETURNING id INTO v_id; END IF;
    UPDATE fuentes SET nombre = v_nombre, tipo = coalesce(p->>'tipo', tipo), centro = coalesce(p->>'centro', centro),
      activo = coalesce((p->>'activo')::boolean, activo), solo_auditor = coalesce((p->>'solo_auditor')::boolean, solo_auditor)
    WHERE id = v_id;
  EXCEPTION WHEN check_violation OR invalid_text_representation THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Revisá los valores');
  END;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'param_fuente', jsonb_build_object('id', v_id, 'nombre', v_nombre));
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

CREATE OR REPLACE FUNCTION param_general_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; k text; v jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  FOR k, v IN SELECT * FROM jsonb_each(p) LOOP
    IF k IN ('dias_retroactivos','horas_edicion') AND (jsonb_typeof(v) <> 'number' OR v::text::numeric NOT BETWEEN 0 AND 365) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Días y horas: número entre 0 y 365'); END IF;
    IF k = 'revision' AND v #>> '{}' NOT IN ('todas','alertas','ninguna') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Revisión: todas, alertas o ninguna'); END IF;
    IF k IN ('medios_pago','turnos') AND jsonb_typeof(v) <> 'array' THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Lista inválida'); END IF;
    UPDATE parametros_carga SET valor = v, actualizado_por = (yo->>'id')::int, actualizado_en = now() WHERE clave = k;
  END LOOP;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'param_general', p);
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== auditor: usuarios =====================
CREATE OR REPLACE FUNCTION usuarios_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true, 'yo', (yo->>'id')::int,
    'roles', (SELECT jsonb_agg(jsonb_build_object('codigo', r.codigo, 'nombre', r.nombre, 'puede_cargar', r.puede_cargar,
        'puede_ver_reportes', r.puede_ver_reportes, 'puede_ver_auditoria', r.puede_ver_auditoria,
        'puede_gestionar_usuarios', r.puede_gestionar_usuarios,
        'usuarios', (SELECT count(*) FROM usuarios u WHERE u.rol = r.codigo AND u.activo))
      ORDER BY r.puede_gestionar_usuarios, r.puede_ver_reportes) FROM roles r),
    'usuarios', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'dni', u.dni, 'nombre', u.nombre, 'rol', u.rol,
        'rol_nombre', r.nombre, 'activo', u.activo, 'debe_cambiar_pass', u.debe_cambiar_pass,
        'email_mascara', mail_mascara(CASE WHEN u.email_verificado THEN u.email END),
        'bloqueado', coalesce(u.bloqueado_hasta > now(), false), 'ultimo_login', u.ultimo_login, 'creado_en', u.creado_en,
        'cargas_mes', (SELECT count(*) FROM movimientos m WHERE m.cargado_por = u.id AND m.origen = 'carga'
                        AND m.fecha >= date_trunc('month', hoy_ar())::date AND m.estado <> 'anulado'))
      ORDER BY u.activo DESC, u.nombre), '[]') FROM usuarios u JOIN roles r ON r.codigo = u.rol));
END $f$;

CREATE OR REPLACE FUNCTION usuario_crear(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_dni text := regexp_replace(coalesce(p->>'dni', ''), '[^0-9]', '', 'g');
  v_nombre text := regexp_replace(trim(coalesce(p->>'nombre', '')), '\s+', ' ', 'g'); v_rol text := coalesce(p->>'rol', 'operario'); v_id int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF v_dni !~ '^[0-9]{7,8}$' THEN RETURN jsonb_build_object('ok', false, 'error', 'El DNI tiene que tener 7 u 8 números'); END IF;
  IF length(v_nombre) < 3 OR v_nombre !~ ' ' THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné nombre y apellido'); END IF;
  IF NOT EXISTS (SELECT 1 FROM roles WHERE codigo = v_rol) THEN RETURN jsonb_build_object('ok', false, 'error', 'Rol inválido'); END IF;
  IF EXISTS (SELECT 1 FROM usuarios WHERE dni = v_dni) THEN RETURN jsonb_build_object('ok', false, 'error', 'Ya existe un usuario con ese DNI'); END IF;
  INSERT INTO usuarios(dni, nombre, rol, pass_hash, debe_cambiar_pass, email, email_verificado)
    VALUES (v_dni, left(initcap(v_nombre), 80), v_rol, crypt('12345', gen_salt('bf', 10)), true, NULL, false)
    RETURNING id INTO v_id;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'usuario_alta', jsonb_build_object('id', v_id, 'dni', v_dni, 'rol', v_rol));
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

-- cambiar rol, nombre, activar/desactivar, o volver la contraseña a 12345
CREATE OR REPLACE FUNCTION usuario_actualizar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; u usuarios; v_accion text := p->>'accion';
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  SELECT * INTO u FROM usuarios WHERE id = (p->>'id')::int;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No existe ese usuario'); END IF;
  IF u.id = (yo->>'id')::int AND v_accion IN ('desactivar','rol') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'No podés cambiar tu propio rol ni desactivarte'); END IF;
  IF v_accion = 'blanquear' THEN
    UPDATE usuarios SET pass_hash = crypt('12345', gen_salt('bf', 10)), debe_cambiar_pass = true,
      intentos_fallidos = 0, bloqueado_hasta = NULL WHERE id = u.id;
    DELETE FROM sesiones WHERE usuario_id = u.id;
  ELSIF v_accion = 'desactivar' THEN
    UPDATE usuarios SET activo = false WHERE id = u.id; DELETE FROM sesiones WHERE usuario_id = u.id;
  ELSIF v_accion = 'activar' THEN
    UPDATE usuarios SET activo = true, intentos_fallidos = 0, bloqueado_hasta = NULL WHERE id = u.id;
  ELSIF v_accion = 'rol' THEN
    IF NOT EXISTS (SELECT 1 FROM roles WHERE codigo = p->>'rol') THEN RETURN jsonb_build_object('ok', false, 'error', 'Rol inválido'); END IF;
    UPDATE usuarios SET rol = p->>'rol' WHERE id = u.id; DELETE FROM sesiones WHERE usuario_id = u.id;
  ELSIF v_accion = 'nombre' THEN
    IF length(trim(coalesce(p->>'nombre', ''))) < 3 THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné nombre y apellido'); END IF;
    UPDATE usuarios SET nombre = left(initcap(regexp_replace(trim(p->>'nombre'), '\s+', ' ', 'g')), 80) WHERE id = u.id;
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'Acción inválida');
  END IF;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'usuario_' || v_accion, jsonb_build_object('id', u.id, 'dni', u.dni, 'rol', p->>'rol'));
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== tablero: no mostrar lo anulado =====================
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
              'imp', m.imputacion, 'cat', m.categoria, 'src', f.nombre, 'e', m.estado) ORDER BY m.id), '[]')
            FROM movimientos m LEFT JOIN fuentes f ON f.id = m.fuente_id
            WHERE extract(year FROM m.fecha) = p_anio AND extract(month FROM m.fecha) = p_mes AND m.estado <> 'anulado')
  );
$function$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION hoy_ar(), param(text), sesion_ok(text), mov_json(movimientos),
  carga_inicio(text, jsonb), carga_guardar(text, jsonb), carga_listar(text, jsonb), carga_anular(text, jsonb),
  carga_revisar(text, jsonb), carga_resumen(text, jsonb), param_concepto_guardar(text, jsonb),
  param_fuente_guardar(text, jsonb), param_general_guardar(text, jsonb),
  usuarios_listar(text, jsonb), usuario_crear(text, jsonb), usuario_actualizar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  carga_inicio(text, jsonb), carga_guardar(text, jsonb), carga_listar(text, jsonb), carga_anular(text, jsonb),
  carga_revisar(text, jsonb), carga_resumen(text, jsonb), param_concepto_guardar(text, jsonb),
  param_fuente_guardar(text, jsonb), param_general_guardar(text, jsonb),
  usuarios_listar(text, jsonb), usuario_crear(text, jsonb), usuario_actualizar(text, jsonb)
TO portal_api;

COMMIT;
