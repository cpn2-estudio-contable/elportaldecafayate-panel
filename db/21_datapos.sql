-- 21 · DATAPOS: liquidaciones, impuestos, ventas (cupones), calendario y contracargos de las tarjetas, QR y transferencias,
-- traídos todos los días por la API de DATAPOS (api/datapos.js, tarea programada del Worker).
-- El Worker normaliza (fechas ISO, importes numéricos) y llama a datapos_guardar(tipo, filas) en partes; el panel lee con
-- datapos_resumen(token, {desde, hasta}). Aditiva e idempotente: se corre como portal_owner después de 20_cashflow_real.sql.
BEGIN;

CREATE TABLE IF NOT EXISTS datapos_liquidaciones (
  id text PRIMARY KEY,                       -- id de DATAPOS
  fecha date NOT NULL,                       -- fecha de pago / acreditación
  marca text, tarjeta text, comercio text, provincia text, banco text, establecimiento text,
  tipo text, numero text,
  facturado_debito numeric(16,2), facturado_credito numeric(16,2), facturado_credito_cuotas numeric(16,2),
  facturado_descontado numeric(16,2), facturado_otro numeric(16,2), total_facturado numeric(16,2),
  descontado_arancel numeric(16,2), descontado_promocion numeric(16,2), descontado_impuesto numeric(16,2),
  descontado_cuota numeric(16,2), descontado_adelanto numeric(16,2), descontado_otro numeric(16,2),
  total_descontado numeric(16,2), total_acreditado numeric(16,2),
  acreditada boolean,
  detalle jsonb,                             -- ventas y descuentos renglón por renglón
  actualizado timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS datapos_liq_fecha ON datapos_liquidaciones(fecha);

CREATE TABLE IF NOT EXISTS datapos_impuestos (
  liquidacion_id text PRIMARY KEY,
  fecha date NOT NULL, marca text, tarjeta text, establecimiento text, tipo text, numero text,
  iva_105 numeric(16,2), iva_21 numeric(16,2), iva numeric(16,2), impuesto_otros numeric(16,2), total_impuestos numeric(16,2),
  ret_iva numeric(16,2), ret_iibb numeric(16,2), ret_ganancias numeric(16,2), ret_otros numeric(16,2), total_retenciones numeric(16,2),
  per_iva numeric(16,2), per_iibb numeric(16,2), per_ganancias numeric(16,2), per_otros numeric(16,2), total_percepciones numeric(16,2),
  detalle jsonb,                             -- cada concepto: tipo, motivo, descripción (jurisdicción, SIRTAC), porcentaje, importe
  actualizado timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS datapos_imp_fecha ON datapos_impuestos(fecha);

-- cada venta (cupón): se cruza con los cierres de turno por lote/establecimiento y con la liquidación que la pagó
CREATE TABLE IF NOT EXISTS datapos_operaciones (
  id text PRIMARY KEY,
  fecha_venta timestamp, fecha_presentacion date, fecha_pago date,
  marca text, tarjeta text, establecimiento text, terminal text, lote text, comprobante text, cuotas int,
  importe numeric(16,2), arancel numeric(16,2), autorizacion text, plan text, billetera text,
  nro_liquidacion text, liquidacion_id text, acreditada boolean,
  actualizado timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS datapos_op_venta ON datapos_operaciones((fecha_venta::date));
CREATE INDEX IF NOT EXISTS datapos_op_pago ON datapos_operaciones(fecha_pago);
CREATE INDEX IF NOT EXISTS datapos_op_lote ON datapos_operaciones(establecimiento, lote);

CREATE TABLE IF NOT EXISTS datapos_calendario (
  fecha date PRIMARY KEY, vendido numeric(16,2), acreditado numeric(16,2),
  actualizado timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS datapos_rechazos (
  id text PRIMARY KEY,
  fecha date, marca text, tarjeta text, establecimiento text, motivo text, descripcion text, importe numeric(16,2),
  estado text, lote text, comprobante text, autorizacion text, fecha_transferencia date, fecha_presentacion date,
  actualizado timestamptz NOT NULL DEFAULT now()
);

-- registro de cada sincronización (automática o pedida desde el panel)
CREATE TABLE IF NOT EXISTS datapos_sync (
  id bigserial PRIMARY KEY,
  inicio timestamptz NOT NULL DEFAULT now(), fin timestamptz,
  origen text NOT NULL DEFAULT 'cron',       -- cron | manual
  desde date, hasta date, ok boolean, cantidades jsonb, error text
);

-- Guarda una parte de lo que trajo la API. Solo la llama el Worker (rol portal_api), nunca el navegador.
CREATE OR REPLACE FUNCTION datapos_guardar(p_tipo text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE n int := 0;
BEGIN
  IF jsonb_typeof(p) <> 'array' THEN RETURN jsonb_build_object('ok', false, 'error', 'filas debe ser un array'); END IF;
  IF p_tipo = 'liquidaciones' THEN
    INSERT INTO datapos_liquidaciones AS t (id, fecha, marca, tarjeta, comercio, provincia, banco, establecimiento, tipo, numero,
      facturado_debito, facturado_credito, facturado_credito_cuotas, facturado_descontado, facturado_otro, total_facturado,
      descontado_arancel, descontado_promocion, descontado_impuesto, descontado_cuota, descontado_adelanto, descontado_otro,
      total_descontado, total_acreditado, acreditada, detalle)
    SELECT r.id, r.fecha, r.marca, r.tarjeta, r.comercio, r.provincia, r.banco, r.establecimiento, r.tipo, r.numero,
      r.facturado_debito, r.facturado_credito, r.facturado_credito_cuotas, r.facturado_descontado, r.facturado_otro, r.total_facturado,
      r.descontado_arancel, r.descontado_promocion, r.descontado_impuesto, r.descontado_cuota, r.descontado_adelanto, r.descontado_otro,
      r.total_descontado, r.total_acreditado, r.acreditada, r.detalle
    FROM jsonb_to_recordset(p) AS r(id text, fecha date, marca text, tarjeta text, comercio text, provincia text, banco text,
      establecimiento text, tipo text, numero text, facturado_debito numeric, facturado_credito numeric, facturado_credito_cuotas numeric,
      facturado_descontado numeric, facturado_otro numeric, total_facturado numeric, descontado_arancel numeric, descontado_promocion numeric,
      descontado_impuesto numeric, descontado_cuota numeric, descontado_adelanto numeric, descontado_otro numeric,
      total_descontado numeric, total_acreditado numeric, acreditada boolean, detalle jsonb)
    WHERE r.id IS NOT NULL AND r.fecha IS NOT NULL
    ON CONFLICT (id) DO UPDATE SET fecha = EXCLUDED.fecha, marca = EXCLUDED.marca, tarjeta = EXCLUDED.tarjeta, comercio = EXCLUDED.comercio,
      provincia = EXCLUDED.provincia, banco = EXCLUDED.banco, establecimiento = EXCLUDED.establecimiento, tipo = EXCLUDED.tipo,
      numero = EXCLUDED.numero, facturado_debito = EXCLUDED.facturado_debito, facturado_credito = EXCLUDED.facturado_credito,
      facturado_credito_cuotas = EXCLUDED.facturado_credito_cuotas, facturado_descontado = EXCLUDED.facturado_descontado,
      facturado_otro = EXCLUDED.facturado_otro, total_facturado = EXCLUDED.total_facturado, descontado_arancel = EXCLUDED.descontado_arancel,
      descontado_promocion = EXCLUDED.descontado_promocion, descontado_impuesto = EXCLUDED.descontado_impuesto,
      descontado_cuota = EXCLUDED.descontado_cuota, descontado_adelanto = EXCLUDED.descontado_adelanto, descontado_otro = EXCLUDED.descontado_otro,
      total_descontado = EXCLUDED.total_descontado, total_acreditado = EXCLUDED.total_acreditado, acreditada = EXCLUDED.acreditada,
      detalle = coalesce(EXCLUDED.detalle, t.detalle), actualizado = now();
  ELSIF p_tipo = 'impuestos' THEN
    INSERT INTO datapos_impuestos AS t (liquidacion_id, fecha, marca, tarjeta, establecimiento, tipo, numero, iva_105, iva_21, iva,
      impuesto_otros, total_impuestos, ret_iva, ret_iibb, ret_ganancias, ret_otros, total_retenciones, per_iva, per_iibb, per_ganancias,
      per_otros, total_percepciones, detalle)
    SELECT r.id, r.fecha, r.marca, r.tarjeta, r.establecimiento, r.tipo, r.numero, r.iva_105, r.iva_21, r.iva, r.impuesto_otros,
      r.total_impuestos, r.ret_iva, r.ret_iibb, r.ret_ganancias, r.ret_otros, r.total_retenciones, r.per_iva, r.per_iibb, r.per_ganancias,
      r.per_otros, r.total_percepciones, r.detalle
    FROM jsonb_to_recordset(p) AS r(id text, fecha date, marca text, tarjeta text, establecimiento text, tipo text, numero text,
      iva_105 numeric, iva_21 numeric, iva numeric, impuesto_otros numeric, total_impuestos numeric, ret_iva numeric, ret_iibb numeric,
      ret_ganancias numeric, ret_otros numeric, total_retenciones numeric, per_iva numeric, per_iibb numeric, per_ganancias numeric,
      per_otros numeric, total_percepciones numeric, detalle jsonb)
    WHERE r.id IS NOT NULL AND r.fecha IS NOT NULL
    ON CONFLICT (liquidacion_id) DO UPDATE SET fecha = EXCLUDED.fecha, marca = EXCLUDED.marca, tarjeta = EXCLUDED.tarjeta,
      establecimiento = EXCLUDED.establecimiento, tipo = EXCLUDED.tipo, numero = EXCLUDED.numero, iva_105 = EXCLUDED.iva_105,
      iva_21 = EXCLUDED.iva_21, iva = EXCLUDED.iva, impuesto_otros = EXCLUDED.impuesto_otros, total_impuestos = EXCLUDED.total_impuestos,
      ret_iva = EXCLUDED.ret_iva, ret_iibb = EXCLUDED.ret_iibb, ret_ganancias = EXCLUDED.ret_ganancias, ret_otros = EXCLUDED.ret_otros,
      total_retenciones = EXCLUDED.total_retenciones, per_iva = EXCLUDED.per_iva, per_iibb = EXCLUDED.per_iibb,
      per_ganancias = EXCLUDED.per_ganancias, per_otros = EXCLUDED.per_otros, total_percepciones = EXCLUDED.total_percepciones,
      detalle = coalesce(EXCLUDED.detalle, t.detalle), actualizado = now();
  ELSIF p_tipo = 'operaciones' THEN
    INSERT INTO datapos_operaciones (id, fecha_venta, fecha_presentacion, fecha_pago, marca, tarjeta, establecimiento, terminal, lote,
      comprobante, cuotas, importe, arancel, autorizacion, plan, billetera, nro_liquidacion, liquidacion_id, acreditada)
    SELECT r.id, r.fecha_venta, r.fecha_presentacion, r.fecha_pago, r.marca, r.tarjeta, r.establecimiento, r.terminal, r.lote,
      r.comprobante, r.cuotas, r.importe, r.arancel, r.autorizacion, r.plan, r.billetera, r.nro_liquidacion, r.liquidacion_id, r.acreditada
    FROM jsonb_to_recordset(p) AS r(id text, fecha_venta timestamp, fecha_presentacion date, fecha_pago date, marca text, tarjeta text,
      establecimiento text, terminal text, lote text, comprobante text, cuotas int, importe numeric, arancel numeric, autorizacion text,
      plan text, billetera text, nro_liquidacion text, liquidacion_id text, acreditada boolean)
    WHERE r.id IS NOT NULL
    ON CONFLICT (id) DO UPDATE SET fecha_venta = EXCLUDED.fecha_venta, fecha_presentacion = EXCLUDED.fecha_presentacion,
      fecha_pago = EXCLUDED.fecha_pago, marca = EXCLUDED.marca, tarjeta = EXCLUDED.tarjeta, establecimiento = EXCLUDED.establecimiento,
      terminal = EXCLUDED.terminal, lote = EXCLUDED.lote, comprobante = EXCLUDED.comprobante, cuotas = EXCLUDED.cuotas,
      importe = EXCLUDED.importe, arancel = EXCLUDED.arancel, autorizacion = EXCLUDED.autorizacion, plan = EXCLUDED.plan,
      billetera = EXCLUDED.billetera, nro_liquidacion = EXCLUDED.nro_liquidacion, liquidacion_id = EXCLUDED.liquidacion_id,
      acreditada = EXCLUDED.acreditada, actualizado = now();
  ELSIF p_tipo = 'calendario' THEN
    INSERT INTO datapos_calendario (fecha, vendido, acreditado)
    SELECT r.fecha, r.vendido, r.acreditado FROM jsonb_to_recordset(p) AS r(fecha date, vendido numeric, acreditado numeric)
    WHERE r.fecha IS NOT NULL
    ON CONFLICT (fecha) DO UPDATE SET vendido = EXCLUDED.vendido, acreditado = EXCLUDED.acreditado, actualizado = now();
  ELSIF p_tipo = 'rechazos' THEN
    INSERT INTO datapos_rechazos (id, fecha, marca, tarjeta, establecimiento, motivo, descripcion, importe, estado, lote, comprobante,
      autorizacion, fecha_transferencia, fecha_presentacion)
    SELECT r.id, r.fecha, r.marca, r.tarjeta, r.establecimiento, r.motivo, r.descripcion, r.importe, r.estado, r.lote, r.comprobante,
      r.autorizacion, r.fecha_transferencia, r.fecha_presentacion
    FROM jsonb_to_recordset(p) AS r(id text, fecha date, marca text, tarjeta text, establecimiento text, motivo text, descripcion text,
      importe numeric, estado text, lote text, comprobante text, autorizacion text, fecha_transferencia date, fecha_presentacion date)
    WHERE r.id IS NOT NULL
    ON CONFLICT (id) DO UPDATE SET fecha = EXCLUDED.fecha, motivo = EXCLUDED.motivo, descripcion = EXCLUDED.descripcion,
      importe = EXCLUDED.importe, estado = EXCLUDED.estado, fecha_transferencia = EXCLUDED.fecha_transferencia, actualizado = now();
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'tipo desconocido');
  END IF;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'tipo', p_tipo, 'filas', n);
END $f$;

-- abre y cierra el registro de una sincronización
CREATE OR REPLACE FUNCTION datapos_sync_registrar(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_id bigint;
BEGIN
  IF p ? 'id' THEN
    UPDATE datapos_sync SET fin = now(), ok = (p->>'ok')::boolean, cantidades = p->'cantidades', error = left(p->>'error', 500)
     WHERE id = (p->>'id')::bigint;
    RETURN jsonb_build_object('ok', true, 'id', (p->>'id')::bigint);
  END IF;
  INSERT INTO datapos_sync (origen, desde, hasta) VALUES (coalesce(p->>'origen', 'cron'), (p->>'desde')::date, (p->>'hasta')::date)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

-- Lo que muestra el panel: costo por procesadora, impuestos, acreditaciones futuras, alertas y la última sincronización.
-- p: {desde, hasta} (fechas de liquidación). Por defecto, el mes en curso.
CREATE OR REPLACE FUNCTION datapos_resumen(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_desde date; v_hasta date; v_hoy date := (now() AT TIME ZONE 'America/Argentina/Buenos_Aires')::date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT ((yo->>'puede_ver_reportes')::boolean OR (yo->>'puede_ver_auditoria')::boolean) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso');
  END IF;
  BEGIN
    v_desde := coalesce((p->>'desde')::date, date_trunc('month', v_hoy)::date);
    v_hasta := coalesce((p->>'hasta')::date, (date_trunc('month', v_hoy) + interval '1 month - 1 day')::date);
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Fechas inválidas');
  END;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta,
    -- costo de vender con tarjeta, por procesadora (marca de DATAPOS) y tarjeta
    'por_procesadora', (SELECT coalesce(jsonb_agg(x ORDER BY x.facturado DESC), '[]') FROM (
      SELECT marca, sum(total_facturado) facturado, sum(descontado_arancel) arancel, sum(descontado_impuesto) impuestos,
             sum(descontado_cuota) cuotas, sum(descontado_promocion + descontado_adelanto + descontado_otro) otros,
             sum(total_descontado) descontado, sum(total_acreditado) acreditado, count(*) liquidaciones,
             round(100 * sum(descontado_arancel) / nullif(sum(total_facturado), 0), 2) pct_arancel,
             round(100 * sum(total_descontado) / nullif(sum(total_facturado), 0), 2) pct_descontado
        FROM datapos_liquidaciones WHERE fecha BETWEEN v_desde AND v_hasta GROUP BY marca) x),
    -- impuestos, retenciones y percepciones del período (para el estudio)
    -- se suma el detalle de cada liquidación: la API deja en 0 las columnas ret_iibb/ret_otros aunque haya SIRTAC
    'impuestos', (SELECT jsonb_object_agg(k, v) FROM (
      SELECT k, sum(importe) v FROM (
        SELECT CASE WHEN d->>'tipo' ILIKE 'IMP%' THEN CASE WHEN d->>'motivo' ILIKE 'IVA' THEN 'iva' ELSE 'impuesto_otros' END
                    ELSE CASE WHEN d->>'tipo' ILIKE 'RET%' THEN 'ret_' ELSE 'per_' END
                         || CASE WHEN d->>'motivo' ILIKE 'IVA' THEN 'iva' WHEN d->>'motivo' ILIKE '%IIBB%' THEN 'iibb'
                                 WHEN d->>'motivo' ILIKE 'GANANCIA%' THEN 'ganancias' ELSE 'otros' END END k,
               nullif(replace(d->>'importe', ',', ''), '')::numeric importe
          FROM datapos_impuestos i,
               jsonb_array_elements(CASE WHEN jsonb_typeof(i.detalle) = 'array' THEN i.detalle ELSE '[]' END) d
         WHERE i.fecha BETWEEN v_desde AND v_hasta
        UNION ALL  -- liquidaciones sin detalle: columnas resumen
        SELECT x.k, x.v FROM datapos_impuestos i, LATERAL (VALUES ('iva', i.iva), ('impuesto_otros', i.impuesto_otros),
               ('ret_iva', i.ret_iva), ('ret_iibb', i.ret_iibb), ('ret_ganancias', i.ret_ganancias), ('ret_otros', i.ret_otros),
               ('per_iva', i.per_iva), ('per_iibb', i.per_iibb), ('per_ganancias', i.per_ganancias), ('per_otros', i.per_otros)) x(k, v)
         WHERE i.fecha BETWEEN v_desde AND v_hasta AND jsonb_typeof(i.detalle) IS DISTINCT FROM 'array'
      ) t GROUP BY k) s),
    'iibb_por_concepto', (SELECT coalesce(jsonb_agg(x ORDER BY x.importe DESC), '[]') FROM (
      SELECT d->>'descripcion' concepto, sum(nullif(replace(d->>'importe', ',', ''), '')::numeric) importe
        FROM datapos_impuestos i, jsonb_array_elements(coalesce(i.detalle, '[]')) d
       WHERE i.fecha BETWEEN v_desde AND v_hasta AND d->>'motivo' ILIKE '%IIBB%' GROUP BY 1) x),
    -- lo que falta cobrar: calendario desde mañana (incluye todas las procesadoras que informa DATAPOS)
    'a_acreditar', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', fecha, 'importe', acreditado) ORDER BY fecha), '[]')
        FROM datapos_calendario WHERE fecha > v_hoy AND acreditado <> 0),
    'calendario', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', fecha, 'vendido', vendido, 'acreditado', acreditado) ORDER BY fecha), '[]')
        FROM datapos_calendario WHERE fecha BETWEEN v_desde AND v_hasta),
    -- alertas: descuentos fuera de lo normal, liquidaciones sin ventas que descuentan, ajustes y contracargos
    'alertas', (SELECT coalesce(jsonb_agg(x ORDER BY x.fecha DESC), '[]') FROM (
      SELECT fecha, 'descuento_alto' tipo, marca, tarjeta, numero, total_facturado facturado, total_descontado importe,
             round(100 * total_descontado / total_facturado, 1) pct
        FROM datapos_liquidaciones WHERE fecha BETWEEN v_desde AND v_hasta AND total_facturado > 0 AND total_descontado / total_facturado > 0.08
      UNION ALL
      SELECT fecha, 'ajuste', marca, tarjeta, numero, total_facturado, total_acreditado, NULL
        FROM datapos_liquidaciones WHERE fecha BETWEEN v_desde AND v_hasta AND tipo = 'G'
      UNION ALL
      SELECT fecha, lower(motivo), marca, tarjeta, comprobante, NULL, importe, NULL
        FROM datapos_rechazos WHERE fecha BETWEEN v_desde AND v_hasta) x),
    'ultima_sync', (SELECT to_jsonb(s) - 'cantidades' || jsonb_build_object('cantidades', s.cantidades)
        FROM datapos_sync s ORDER BY id DESC LIMIT 1));
END $f$;

GRANT SELECT ON datapos_liquidaciones, datapos_impuestos, datapos_operaciones, datapos_calendario, datapos_rechazos, datapos_sync TO portal_api;
GRANT EXECUTE ON FUNCTION datapos_guardar(text, jsonb), datapos_sync_registrar(jsonb), datapos_resumen(text, jsonb) TO portal_api;

COMMIT;
