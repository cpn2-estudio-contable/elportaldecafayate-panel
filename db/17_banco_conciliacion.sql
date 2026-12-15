-- 17 · Extracto bancario con detalle y conciliación automática (control cruzado banco ↔ caja ↔ administración)
-- Aditiva e idempotente. Se corre como portal_owner después de 16_bases_operarios.sql.
--
-- Hasta acá el banco guardaba sólo totales por día (banco_dias / banco_grupos). Para emparejar hace falta cada movimiento:
--   * banco_movimientos: un renglón por movimiento del extracto (Macro se lee sin IA, por causal y concepto).
--   * banco_conciliacion: qué registro de la plataforma justifica cada movimiento del banco (depósito de caja, pago desde el
--     banco, movimiento de administración, cobranza). Puede ser varios a uno (7 depósitos del banco = 1 depósito de la caja).
-- Qué hace solo al subir el extracto:
--   1. Empareja por importe y fecha (±3 días): depósitos de caja, pagos desde el banco, cobranzas y movimientos de administración.
--   2. Empareja por día los depósitos de efectivo partidos (el banco los acredita en varias operaciones).
--   3. Cobros con QR y tarjetas: son ventas; se controlan por día contra los cierres (no uno por uno).
--   4. Comisiones, IVA e impuestos del banco: genera el gasto (fuente "Extracto Bancario").
--   5. Transferencia de un cliente con CUIT conocido: genera la cobranza y la suma a su cuenta corriente.
--   6. Lo que quedó suelto: el banco sin registro va a "por revisar"; lo anotado sin respaldo en el banco, al control cruzado.
-- Además: el precio por litro que trae el cierre de turno actualiza solo los precios de combustible.

BEGIN;

-- ===================== parámetros =====================
INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('comision_qr', '0.968', 'Comisión (%) que el banco descuenta a cada cobro con QR / pago con transferencia (0,8% + IVA)'),
  ('dias_conciliacion', '3', 'Días de diferencia admitidos entre el registro y el movimiento del banco')
ON CONFLICT (clave) DO NOTHING;
-- 'cuit_empresa' se guarda solo con el primer extracto que se sube (viene en el pie del archivo)

INSERT INTO conceptos_carga(nombre, tipo, categoria, linea_cf, comportamiento, naturaleza, frecuencia, centro,
  controlable, pide_observacion, pide_turno, quien_carga, ayuda, orden)
SELECT 'RETENCIONES Y PERCEPCIONES BANCARIAS', 'egreso', 'IMPUESTOS', c.linea_cf, c.comportamiento, c.naturaleza, 'diaria', 'General',
       false, false, false, 'auditor', 'Las genera el sistema desde el extracto (IIBB, SIRCREB, percepciones)', c.orden + 1
  FROM conceptos_carga c WHERE c.nombre = 'IMP. LEY 25413'
ON CONFLICT (nombre) DO NOTHING;

-- ===================== movimientos del banco =====================
CREATE TABLE IF NOT EXISTS banco_movimientos (
  id bigserial PRIMARY KEY,
  banco text NOT NULL,                          -- codigo de parametros_carga.bancos_carga
  cuenta text NOT NULL,
  fecha date NOT NULL,
  orden int NOT NULL DEFAULT 0,                 -- orden dentro del día: mayor = más tarde
  referencia text,
  causal text,
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL,               -- + crédito, − débito
  saldo numeric(16,2),
  grupo text NOT NULL CHECK (grupo IN ('tarjetas','qr_billeteras','transferencias_recibidas','depositos_efectivo',
     'transferencias_enviadas','pago_combustible','sueldos','impuestos','comisiones_gastos','prestamos',
     'debitos_automaticos','cheques','otros_creditos','otros_debitos')),
  subgrupo text NOT NULL DEFAULT '',
  cuit text,                                    -- de quien paga / a quien se paga, si el concepto lo trae
  contraparte text,
  estado text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente','conciliado','revisado')),
  nota text,
  revisado_por int REFERENCES usuarios(id),
  revisado_en timestamptz,
  archivo text,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS banco_mov_unico ON banco_movimientos(banco, cuenta, fecha, coalesce(referencia, ''), coalesce(causal, ''), importe, coalesce(saldo, 0));
CREATE INDEX IF NOT EXISTS banco_mov_fecha ON banco_movimientos(banco, cuenta, fecha);
CREATE INDEX IF NOT EXISTS banco_mov_pendientes ON banco_movimientos(fecha) WHERE estado = 'pendiente';

CREATE TABLE IF NOT EXISTS banco_conciliacion (
  id bigserial PRIMARY KEY,
  banco_mov_id bigint NOT NULL REFERENCES banco_movimientos(id) ON DELETE CASCADE,
  ref_tipo text NOT NULL CHECK (ref_tipo IN ('deposito','movimiento','cobranza')),
  ref_id bigint NOT NULL,
  modo text NOT NULL DEFAULT 'auto' CHECK (modo IN ('auto','manual','creado')),   -- creado: el registro lo generó el sistema desde el banco
  creado_por int REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  UNIQUE (banco_mov_id, ref_tipo, ref_id)
);
CREATE INDEX IF NOT EXISTS banco_conc_ref ON banco_conciliacion(ref_tipo, ref_id);

-- ===================== clasificar un movimiento (formato Macro; sirve de base para otros bancos) =====================
CREATE OR REPLACE FUNCTION banco_clasificar(p_causal text, p_concepto text, p_importe numeric,
  OUT grupo text, OUT subgrupo text, OUT cuit text, OUT contraparte text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE c text := upper(coalesce(p_concepto, '')); emp text := coalesce(param('cuit_empresa') #>> '{}', ''); cred boolean := p_importe > 0;
BEGIN
  subgrupo := '';
  cuit := substring(c FROM '(?:^|[^0-9])((?:20|23|24|27|30|33|34)[0-9]{9})(?:[^0-9]|$)');
  contraparte := nullif(trim(substring(c FROM ':\s*([^:]*?)\s*-\s*[0-9]{11}')), '');      -- "ING TRANSF:HECTOR CRUZ-20364878169"
  IF contraparte IS NULL AND c ~ '^TRANSF [A-Z]' THEN contraparte := nullif(trim(substring(c FROM '^TRANSF ([^0-9]+)')), ''); END IF;
  IF contraparte ~ '^[A-Z0-9]{20,}$' OR contraparte ~ '^ORD' THEN contraparte := NULL; END IF;   -- código de operación, no un nombre

  IF c ~ 'VISA|MASTER|CABAL|NARANJA|AMEX|AMERICAN EXP|PRISMA|PAYWAY|FISERV|FIRST DATA|MAESTRO|ELECTRON|LIQ.*TARJ|TARJ.*LIQ' THEN
    grupo := 'tarjetas';
    subgrupo := coalesce(substring(c FROM '(VISA|MASTER|CABAL|NARANJA|AMEX|AMERICAN EXP|MAESTRO|ELECTRON)'), 'Tarjetas');
  ELSIF cred THEN
    IF c LIKE 'PAGO PCT%' THEN grupo := 'qr_billeteras'; subgrupo := 'Pago con transferencia (QR)';
    ELSIF c LIKE 'AJUSTE TRANSF%' THEN grupo := 'qr_billeteras'; subgrupo := 'Ajuste';
    ELSIF c ~ 'NUMERO DE OPERACION|^DEP[OÓ]SITO|DEP\. EFECTIVO|DEPOSITO EFECTIVO|DEP EFVO' OR p_causal = '4329' THEN
      grupo := 'depositos_efectivo'; subgrupo := 'Efectivo';
    ELSIF c ~ 'MERCADO ?PAGO' THEN grupo := 'qr_billeteras'; subgrupo := 'Mercado Pago';
    ELSIF c ~ 'TRANSF|CREDIN|TRF' THEN
      IF cuit IS NOT NULL AND cuit = emp AND c LIKE 'ING TRANSF%' THEN grupo := 'otros_creditos'; subgrupo := 'Cuenta propia';
      ELSIF cuit IS NOT NULL AND cuit = emp THEN grupo := 'qr_billeteras'; subgrupo := 'Transferencia a la cuenta (QR)';
      ELSE grupo := 'transferencias_recibidas'; subgrupo := coalesce(contraparte, 'Clientes');
      END IF;
    ELSIF c ~ 'CHEQUE|CHQ|ECHEQ' THEN grupo := 'cheques'; subgrupo := 'Cheques depositados';
    ELSIF c ~ 'PRESTAMO' THEN grupo := 'prestamos';
    ELSE grupo := 'otros_creditos';
    END IF;
  ELSE
    IF c ~ 'IVA' THEN grupo := 'impuestos'; subgrupo := 'IVA';
    ELSIF c ~ '25413|25\.413|DEB.*CRED|IMP.*DEB|IMP.*CRED|LEY 25' THEN grupo := 'impuestos'; subgrupo := 'Ley 25413';
    ELSIF c ~ 'IIBB|INGRESOS BRUTOS|SIRCREB|PERCEP|RETENC|IMPUESTO|SELLOS' THEN grupo := 'impuestos'; subgrupo := 'Retenciones y percepciones';
    ELSIF c ~ 'COMISION|COMIS\.|COM\.|MANTENIMIENTO|CARGO|GASTO|SERV\. ?CTA' THEN grupo := 'comisiones_gastos'; subgrupo := 'Comisiones';
    ELSIF c ~ 'SUELDO|HABERES|REMUNERAC' THEN grupo := 'sueldos';
    ELSIF c ~ 'REFINOR|REFINERIA' THEN grupo := 'pago_combustible'; subgrupo := 'Refinor';
    ELSIF c ~ 'PRESTAMO|CUOTA' THEN grupo := 'prestamos';
    ELSIF c ~ 'CHEQUE|CHQ|ECHEQ' THEN grupo := 'cheques';
    ELSIF c ~ 'DEBITO AUTOMATICO|DEB\.? ?AUT' THEN grupo := 'debitos_automaticos';
    ELSIF c ~ 'TRANSF|TRF' THEN grupo := 'transferencias_enviadas'; subgrupo := coalesce(contraparte, '');
    ELSE grupo := 'otros_debitos';
    END IF;
  END IF;
  subgrupo := left(coalesce(subgrupo, ''), 60);
END $f$;

-- ===================== rehacer los totales de un día (banco_dias / banco_grupos) desde el detalle =====================
CREATE OR REPLACE FUNCTION banco_dia_refrescar(p_banco text, p_cuenta text, p_fecha date, p_uid int) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_dia bigint;
BEGIN
  DELETE FROM banco_dias WHERE banco = p_banco AND cuenta = p_cuenta AND fecha = p_fecha;
  INSERT INTO banco_dias(banco, cuenta, fecha, saldo_inicial, saldo_final, creditos, debitos, movimientos, cargado_por)
  SELECT p_banco, p_cuenta, p_fecha,
         (SELECT saldo - importe FROM banco_movimientos WHERE banco = p_banco AND cuenta = p_cuenta AND fecha = p_fecha ORDER BY orden, id LIMIT 1),
         (SELECT saldo FROM banco_movimientos WHERE banco = p_banco AND cuenta = p_cuenta AND fecha = p_fecha ORDER BY orden DESC, id DESC LIMIT 1),
         coalesce(sum(greatest(importe, 0)), 0), coalesce(sum(abs(least(importe, 0))), 0), count(*), p_uid
    FROM banco_movimientos WHERE banco = p_banco AND cuenta = p_cuenta AND fecha = p_fecha
  HAVING count(*) > 0
  RETURNING id INTO v_dia;
  IF v_dia IS NULL THEN RETURN; END IF;
  INSERT INTO banco_grupos(dia_id, grupo, subgrupo, creditos, debitos, cantidad)
    SELECT v_dia, grupo, CASE WHEN grupo = 'transferencias_recibidas' THEN '' ELSE subgrupo END,
           sum(greatest(importe, 0)), sum(abs(least(importe, 0))), count(*)
      FROM banco_movimientos WHERE banco = p_banco AND cuenta = p_cuenta AND fecha = p_fecha
     GROUP BY 2, 3;
END $f$;

-- ===================== registros de la plataforma que deberían verse en el banco (y todavía no tienen par) =====================
-- importe con el signo que tendría en el banco: + entra a la cuenta, − sale
CREATE OR REPLACE FUNCTION banco_registros(p_desde date, p_hasta date)
RETURNS TABLE(tipo text, id bigint, fecha date, importe numeric, cliente_id int, cuit text, deposito_caja boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  SELECT x.* FROM (
    -- depósitos de una caja a la cuenta propia (o sin destino identificado) y pagos hechos desde el banco
    SELECT 'deposito'::text tipo, d.id, d.fecha, CASE WHEN d.sale_de_caja THEN d.importe ELSE -d.importe END importe, NULL::int cliente_id, NULL::text cuit, d.sale_de_caja deposito_caja
      FROM depositos d LEFT JOIN terceros t ON t.id = d.tercero_id
     WHERE d.estado = 'confirmado' AND d.fecha BETWEEN p_desde AND p_hasta
       AND (NOT d.sale_de_caja OR d.tercero_id IS NULL OR t.tipo = 'cuenta_propia')
    UNION ALL
    -- movimientos de administración por banco (gastos, cobranzas, acreditaciones) que no son un depósito
    SELECT 'movimiento', m.id, m.fecha, m.importe, m.cliente_id, cl.cuit, false
      FROM movimientos m JOIN fuentes f ON f.id = m.fuente_id LEFT JOIN clientes_remito cl ON cl.id = m.cliente_id
     WHERE NOT f.lleva_saldo AND m.estado <> 'anulado' AND m.importe <> 0 AND m.fecha BETWEEN p_desde AND p_hasta
       AND NOT EXISTS (SELECT 1 FROM depositos z WHERE z.movimiento_id = m.id)
    UNION ALL
    -- cobranzas por transferencia cargadas directo en la cuenta del cliente
    SELECT 'cobranza', cc.id, cc.fecha, cc.importe, cc.cliente_id, cl.cuit, false
      FROM cliente_cobranzas cc JOIN clientes_remito cl ON cl.id = cc.cliente_id
     WHERE cc.anulado_en IS NULL AND cc.movimiento_id IS NULL AND cc.medio ILIKE 'transf%' AND cc.fecha BETWEEN p_desde AND p_hasta
  ) x
  WHERE NOT EXISTS (SELECT 1 FROM banco_conciliacion k WHERE k.ref_tipo = x.tipo AND k.ref_id = x.id)
$f$;

-- ===================== crear la cobranza de un cliente a partir de una transferencia del banco =====================
CREATE OR REPLACE FUNCTION banco_crear_cobranza(p_mov bigint, p_cliente int, p_uid int, p_modo text) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE b banco_movimientos; c conceptos_carga; cl clientes_remito; v_fb int; v_m bigint; v_bn text;
BEGIN
  SELECT * INTO b FROM banco_movimientos WHERE id = p_mov AND importe > 0;
  SELECT * INTO cl FROM clientes_remito WHERE id = p_cliente;
  IF b.id IS NULL OR cl.id IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO c FROM conceptos_carga WHERE nombre = 'COBRANZA CLIENTE CTA CTE';
  SELECT id INTO v_fb FROM fuentes WHERE tipo = 'banco' AND activo ORDER BY id LIMIT 1;
  v_bn := coalesce((SELECT x->>'nombre' FROM jsonb_array_elements(param('bancos_carga')) x WHERE x->>'codigo' = b.banco), b.banco);
  INSERT INTO movimientos(fecha, concepto, importe, imputacion, categoria, fuente_id, cargado_por, concepto_id, medio_pago,
      comprobante, observacion, periodo, origen, estado, cliente_id, hora)
    VALUES (b.fecha, 'Transferencia de ' || cl.nombre, b.importe, c.nombre, c.categoria, v_fb, p_uid, c.id, 'Transferencia',
      left(b.referencia, 60), v_bn || ': ' || b.concepto, date_trunc('month', b.fecha)::date, 'banco', 'aprobado', cl.id, now())
    RETURNING id INTO v_m;
  INSERT INTO cliente_cobranzas(cliente_id, fecha, importe, medio, detalle, cargado_por, movimiento_id)
    VALUES (cl.id, b.fecha, b.importe, 'Transferencia', v_bn || ' · ' || b.concepto, p_uid, v_m);
  INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por) VALUES (b.id, 'movimiento', v_m, p_modo, p_uid);
  UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = b.id;
  -- aprende el CUIT del cliente para la próxima vez
  IF b.cuit IS NOT NULL AND cl.cuit IS NULL AND b.cuit IS DISTINCT FROM (param('cuit_empresa') #>> '{}')
     AND NOT EXISTS (SELECT 1 FROM clientes_remito z WHERE z.cuit = b.cuit) THEN
    UPDATE clientes_remito SET cuit = b.cuit WHERE id = cl.id;
  END IF;
  IF NOT migrando() THEN
    PERFORM aviso_crear('playa', 'cobranza', 'Cobranza por transferencia de ' || cl.nombre || ': $ ' || num_ar(b.importe),
      'La tomó el sistema del extracto de ' || v_bn || ' del ' || to_char(b.fecha, 'DD/MM') || '. Ya está en su cuenta corriente.',
      jsonb_build_object('cliente_id', cl.id, 'banco_mov_id', b.id), NULL);
  END IF;
  RETURN v_m;
END $f$;

-- ===================== conciliar un período =====================
CREATE OR REPLACE FUNCTION banco_conciliar(p_banco text, p_cuenta text, p_desde date, p_hasta date, p_uid int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE b record; r record; g record; v_tol int := coalesce((param('dias_conciliacion'))::text::int, 3);
  v_emp text := coalesce(param('cuit_empresa') #>> '{}', ''); v_fb int; c conceptos_carga; v_m bigint; v_bn text;
  n_exacto int := 0; n_dep int := 0; n_gasto int := 0; n_cobr int := 0; n_ventas int := 0; k int;
  v_bids bigint[]; v_rids bigint[]; v_bsum numeric; v_rsum numeric;
BEGIN
  v_bn := coalesce((SELECT x->>'nombre' FROM jsonb_array_elements(param('bancos_carga')) x WHERE x->>'codigo' = p_banco), p_banco);
  SELECT id INTO v_fb FROM fuentes WHERE tipo = 'banco' AND activo ORDER BY id LIMIT 1;

  -- 0. si se anuló el registro que justificaba un movimiento, el movimiento vuelve a quedar pendiente
  DELETE FROM banco_conciliacion k2 WHERE
        (k2.ref_tipo = 'deposito' AND EXISTS (SELECT 1 FROM depositos x WHERE x.id = k2.ref_id AND x.estado <> 'confirmado'))
     OR (k2.ref_tipo = 'movimiento' AND EXISTS (SELECT 1 FROM movimientos x WHERE x.id = k2.ref_id AND x.estado = 'anulado'))
     OR (k2.ref_tipo = 'cobranza' AND EXISTS (SELECT 1 FROM cliente_cobranzas x WHERE x.id = k2.ref_id AND x.anulado_en IS NOT NULL));
  UPDATE banco_movimientos m SET estado = 'pendiente'
   WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha BETWEEN p_desde AND p_hasta AND m.estado = 'conciliado'
     AND m.grupo NOT IN ('qr_billeteras','tarjetas') AND NOT EXISTS (SELECT 1 FROM banco_conciliacion k3 WHERE k3.banco_mov_id = m.id);

  CREATE TEMP TABLE IF NOT EXISTS _reg (tipo text, id bigint, fecha date, importe numeric, cliente_id int, cuit text, deposito_caja boolean) ON COMMIT DROP;
  TRUNCATE _reg;
  INSERT INTO _reg SELECT * FROM banco_registros(p_desde - v_tol, p_hasta + v_tol);

  -- 1. uno a uno: mismo importe y fecha cercana (CUIT del cliente primero; un depósito del banco busca depósitos, lo demás, lo demás)
  FOR b IN SELECT * FROM banco_movimientos m WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha BETWEEN p_desde AND p_hasta
             AND m.estado = 'pendiente' AND m.grupo <> 'qr_billeteras' ORDER BY m.fecha, m.orden, m.id LOOP
    SELECT * INTO r FROM _reg x WHERE x.importe = b.importe AND abs(x.fecha - b.fecha) <= v_tol
      ORDER BY (b.cuit IS NOT NULL AND x.cuit = b.cuit) DESC,
               (CASE WHEN b.grupo = 'depositos_efectivo' THEN x.tipo = 'deposito' ELSE x.tipo <> 'deposito' END) DESC,
               abs(x.fecha - b.fecha), (x.fecha <= b.fecha) DESC, x.id
      LIMIT 1;
    IF FOUND THEN
      INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por) VALUES (b.id, r.tipo, r.id, 'auto', p_uid);
      UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = b.id;
      DELETE FROM _reg x WHERE x.tipo = r.tipo AND x.id = r.id;
      IF r.tipo = 'deposito' THEN
        UPDATE depositos SET controlado_en = coalesce(controlado_en, now()), controlado_por = coalesce(controlado_por, p_uid) WHERE id = r.id;
      END IF;
      IF r.cliente_id IS NOT NULL AND b.cuit IS NOT NULL AND b.cuit <> v_emp THEN
        UPDATE clientes_remito SET cuit = b.cuit WHERE id = r.cliente_id AND cuit IS NULL AND nombre NOT ILIKE '%sin identificar%'
           AND NOT EXISTS (SELECT 1 FROM clientes_remito z WHERE z.cuit = b.cuit);
      END IF;
      n_exacto := n_exacto + 1;
    END IF;
  END LOOP;

  -- 2. depósitos de efectivo partidos: lo que acreditó el banco en el día = lo que depositó la caja ese día (o hasta 3 días antes)
  FOR g IN SELECT m.fecha, array_agg(m.id) ids, sum(m.importe) total FROM banco_movimientos m
            WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha BETWEEN p_desde AND p_hasta
              AND m.estado = 'pendiente' AND m.grupo = 'depositos_efectivo' GROUP BY m.fecha ORDER BY m.fecha LOOP
    FOR k IN 0..v_tol LOOP
      SELECT array_agg(x.id), sum(x.importe) INTO v_rids, v_rsum FROM _reg x WHERE x.tipo = 'deposito' AND x.deposito_caja AND x.fecha = g.fecha - k;
      IF v_rsum = g.total THEN
        INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por)
          SELECT bi, 'deposito', ri, 'auto', p_uid FROM unnest(g.ids) bi CROSS JOIN unnest(v_rids) ri ON CONFLICT DO NOTHING;
        UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = ANY(g.ids);
        UPDATE depositos SET controlado_en = coalesce(controlado_en, now()), controlado_por = coalesce(controlado_por, p_uid) WHERE id = ANY(v_rids);
        DELETE FROM _reg x WHERE x.tipo = 'deposito' AND x.id = ANY(v_rids);
        n_dep := n_dep + array_length(g.ids, 1);
        EXIT;
      END IF;
    END LOOP;
  END LOOP;

  -- 2b. transferencias partidas: varias del banco el mismo día suman lo que se anotó en un solo renglón
  FOR r IN SELECT * FROM _reg x WHERE x.tipo <> 'deposito' AND x.importe > 0 ORDER BY x.fecha, x.id LOOP
    SELECT array_agg(m.id), sum(m.importe) INTO v_bids, v_bsum FROM banco_movimientos m
     WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha = r.fecha AND m.estado = 'pendiente' AND m.grupo = 'transferencias_recibidas';
    IF coalesce(array_length(v_bids, 1), 0) > 1 AND v_bsum = r.importe THEN
      INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por) SELECT bi, r.tipo, r.id, 'auto', p_uid FROM unnest(v_bids) bi;
      UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = ANY(v_bids);
      DELETE FROM _reg x WHERE x.tipo = r.tipo AND x.id = r.id;
      n_exacto := n_exacto + array_length(v_bids, 1);
    END IF;
  END LOOP;

  -- 3. comisiones, IVA e impuestos del banco: se genera el gasto (uno por día y concepto)
  FOR g IN SELECT m.fecha, CASE WHEN m.grupo = 'comisiones_gastos' THEN 'COMISIÓN BANCARIA' WHEN m.subgrupo = 'IVA' THEN 'IVA'
                                WHEN m.subgrupo = 'Ley 25413' THEN 'IMP. LEY 25413' ELSE 'RETENCIONES Y PERCEPCIONES BANCARIAS' END cn,
                  array_agg(m.id) ids, sum(m.importe) total, string_agg(DISTINCT trim(m.concepto), ' · ') det
             FROM banco_movimientos m
            WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha BETWEEN p_desde AND p_hasta
              AND m.estado = 'pendiente' AND m.grupo IN ('comisiones_gastos','impuestos') AND m.importe < 0
            GROUP BY 1, 2 LOOP
    SELECT * INTO c FROM conceptos_carga WHERE nombre = g.cn;
    IF c.id IS NULL OR v_fb IS NULL THEN CONTINUE; END IF;
    INSERT INTO movimientos(fecha, concepto, importe, imputacion, categoria, fuente_id, cargado_por, concepto_id, medio_pago,
        observacion, periodo, origen, estado, hora)
      VALUES (g.fecha, v_bn || ' · ' || left(g.det, 150), g.total, c.nombre, c.categoria, v_fb, p_uid, c.id, 'Débito bancario',
        'Generado del extracto (' || array_length(g.ids, 1) || ' débito/s)', date_trunc('month', g.fecha)::date, 'banco', 'aprobado', now())
      RETURNING id INTO v_m;
    INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por) SELECT bi, 'movimiento', v_m, 'creado', p_uid FROM unnest(g.ids) bi;
    UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = ANY(g.ids);
    n_gasto := n_gasto + array_length(g.ids, 1);
  END LOOP;

  -- 4. transferencia de un cliente con CUIT conocido que nadie anotó: se genera la cobranza
  FOR b IN SELECT m.id, cl.id cli FROM banco_movimientos m JOIN clientes_remito cl ON cl.cuit = m.cuit AND cl.activo
            WHERE m.banco = p_banco AND m.cuenta = p_cuenta AND m.fecha BETWEEN p_desde AND p_hasta
              AND m.estado = 'pendiente' AND m.grupo = 'transferencias_recibidas' AND m.importe > 0 ORDER BY m.fecha LOOP
    PERFORM banco_crear_cobranza(b.id, b.cli, p_uid, 'creado');
    n_cobr := n_cobr + 1;
  END LOOP;

  -- 5. cobros con QR y tarjetas: son ventas, se controlan por día contra los cierres
  UPDATE banco_movimientos SET estado = 'conciliado'
   WHERE banco = p_banco AND cuenta = p_cuenta AND fecha BETWEEN p_desde AND p_hasta AND estado = 'pendiente' AND grupo IN ('qr_billeteras','tarjetas');
  GET DIAGNOSTICS n_ventas = ROW_COUNT;

  RETURN jsonb_build_object('uno_a_uno', n_exacto, 'depositos_partidos', n_dep, 'gastos_generados', n_gasto,
    'cobranzas_generadas', n_cobr, 'ventas', n_ventas,
    'por_revisar', (SELECT count(*) FROM banco_movimientos WHERE banco = p_banco AND cuenta = p_cuenta AND fecha BETWEEN p_desde AND p_hasta AND estado = 'pendiente'),
    'sin_banco', (SELECT count(*) FROM banco_registros(p_desde, p_hasta)));
END $f$;

-- ===================== subir el detalle del extracto =====================
-- p: {banco, cuenta, archivo, empresa_cuit, movs: [[fecha, referencia, causal, concepto, importe, saldo, orden], ...], conciliar: {desde, hasta}}
-- El archivo se manda en partes (hasta 1500 movimientos); la última trae "conciliar" con el período completo.
CREATE OR REPLACE FUNCTION banco_movs_cargar(p_uid int, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE v_banco text := p->>'banco'; v_cuenta text; x jsonb; v_fecha date; v_imp numeric; v_sal numeric; v_n int := 0; v_tot int := 0;
  cl record; v_dias date[] := '{}'; d date; v_conc jsonb; v_desde date; v_hasta date; v_bn text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(param('bancos_carga')) b WHERE b->>'codigo' = v_banco) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Elegí el banco'); END IF;
  v_bn := (SELECT b->>'nombre' FROM jsonb_array_elements(param('bancos_carga')) b WHERE b->>'codigo' = v_banco);
  v_cuenta := coalesce(nullif(left(regexp_replace(coalesce(p->>'cuenta', ''), '\s', '', 'g'), 40), ''), 'principal');
  IF coalesce(p->>'empresa_cuit', '') ~ '^[0-9]{11}$' AND param('cuit_empresa') IS NULL THEN
    INSERT INTO parametros_carga(clave, valor, descripcion) VALUES ('cuit_empresa', to_jsonb(p->>'empresa_cuit'), 'CUIT de la empresa (del pie del extracto)')
    ON CONFLICT (clave) DO NOTHING;
  END IF;
  IF jsonb_array_length(coalesce(p->'movs', '[]')) > 1500 THEN RETURN jsonb_build_object('ok', false, 'error', 'Mandá el extracto en partes'); END IF;
  FOR x IN SELECT * FROM jsonb_array_elements(coalesce(p->'movs', '[]')) LOOP
    BEGIN
      v_fecha := (x->>0)::date; v_imp := ia_num(x->4); v_sal := ia_num(x->5);
    EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Hay un renglón del extracto que no se pudo leer'); END;
    IF v_fecha IS NULL OR v_fecha > hoy_ar() OR v_imp IS NULL OR v_imp = 0 OR nullif(trim(x->>3), '') IS NULL THEN CONTINUE; END IF;
    SELECT * INTO cl FROM banco_clasificar(x->>2, x->>3, v_imp);
    INSERT INTO banco_movimientos(banco, cuenta, fecha, orden, referencia, causal, concepto, importe, saldo, grupo, subgrupo, cuit, contraparte, archivo, cargado_por)
      VALUES (v_banco, v_cuenta, v_fecha, coalesce((x->>6)::int, 0), nullif(left(trim(x->>1), 40), ''), nullif(left(trim(x->>2), 20), ''),
              left(trim(x->>3), 200), v_imp, v_sal, cl.grupo, cl.subgrupo, cl.cuit, left(cl.contraparte, 80), left(p->>'archivo', 120), p_uid)
      ON CONFLICT DO NOTHING;
    IF FOUND THEN v_n := v_n + 1; END IF;
    v_tot := v_tot + 1;
    IF NOT v_fecha = ANY(v_dias) THEN v_dias := v_dias || v_fecha; END IF;
  END LOOP;
  FOREACH d IN ARRAY v_dias LOOP PERFORM banco_dia_refrescar(v_banco, v_cuenta, d, p_uid); END LOOP;

  IF p ? 'conciliar' THEN
    BEGIN v_desde := (p#>>'{conciliar,desde}')::date; v_hasta := (p#>>'{conciliar,hasta}')::date;
    EXCEPTION WHEN others THEN v_desde := NULL; END;
    IF v_desde IS NOT NULL AND v_hasta >= v_desde AND v_hasta - v_desde <= 400 THEN
      v_conc := banco_conciliar(v_banco, v_cuenta, v_desde, v_hasta, p_uid);
      IF NOT migrando() THEN
        PERFORM aviso_crear('banco', 'banco', 'Extracto de ' || v_bn || ' del ' || to_char(v_desde, 'DD/MM') || ' al ' || to_char(v_hasta, 'DD/MM'),
          (v_conc->>'uno_a_uno')::int + (v_conc->>'depositos_partidos')::int + (v_conc->>'gastos_generados')::int + (v_conc->>'cobranzas_generadas')::int
            || ' movimientos emparejados solos, ' || (v_conc->>'ventas') || ' cobros con QR y tarjeta, ' || (v_conc->>'por_revisar')
            || ' por revisar y ' || (v_conc->>'sin_banco') || ' registros sin respaldo en el banco.',
          jsonb_build_object('banco', v_banco, 'desde', v_desde, 'hasta', v_hasta), NULL);
        IF EXISTS (SELECT 1 FROM banco_registros(v_desde, v_hasta) r WHERE r.tipo = 'deposito' AND r.deposito_caja) THEN
          PERFORM aviso_crear('caja', 'banco', 'Depósitos de caja que no aparecen en ' || v_bn,
            (SELECT count(*) || ' depósito(s) por $ ' || num_ar(sum(r.importe)) FROM banco_registros(v_desde, v_hasta) r WHERE r.tipo = 'deposito' AND r.deposito_caja)
              || '. Revisá si se depositaron en otra cuenta o si están de más (Bancos → Conciliación).',
            jsonb_build_object('banco', v_banco, 'desde', v_desde, 'hasta', v_hasta), NULL);
        END IF;
      END IF;
    END IF;
  END IF;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (p_uid, 'banco_detalle',
    jsonb_build_object('banco', v_banco, 'cuenta', v_cuenta, 'archivo', p->>'archivo', 'leidos', v_tot, 'nuevos', v_n, 'dias', array_length(v_dias, 1)));
  RETURN jsonb_build_object('ok', true, 'nuevos', v_n, 'repetidos', v_tot - v_n, 'dias', coalesce(array_length(v_dias, 1), 0), 'conciliacion', v_conc);
END $f$;

CREATE OR REPLACE FUNCTION banco_movs_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, aud);
  IF NOT (aud OR 'banco' = ANY(pf.formularios) OR 'pagos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN banco_movs_cargar((yo->>'id')::int, p);
END $f$;

-- ===================== ver la conciliación =====================
-- p: {banco, desde, hasta}. Sin período: el mes del último extracto cargado.
CREATE OR REPLACE FUNCTION banco_conciliacion(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_banco text; v_desde date; v_hasta date; v_cmin date; v_cmax date; v_com numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, aud);
  IF NOT (aud OR 'banco' = ANY(pf.formularios) OR 'pagos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_banco := coalesce(nullif(p->>'banco', ''), (SELECT banco FROM banco_movimientos ORDER BY fecha DESC LIMIT 1), 'macro');
  BEGIN
    v_hasta := coalesce((p->>'hasta')::date, (SELECT max(fecha) FROM banco_movimientos WHERE banco = v_banco));
    v_desde := coalesce((p->>'desde')::date, date_trunc('month', v_hasta)::date);
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END;
  IF v_hasta IS NULL THEN RETURN jsonb_build_object('ok', true, 'vacio', true, 'banco', v_banco); END IF;
  IF v_hasta < v_desde OR v_hasta - v_desde > 400 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  SELECT min(fecha), max(fecha) INTO v_cmin, v_cmax FROM banco_movimientos WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta;
  v_com := coalesce((param('comision_qr'))::text::numeric, 0.968);
  RETURN jsonb_build_object('ok', true, 'banco', v_banco, 'desde', v_desde, 'hasta', v_hasta, 'cubre_desde', v_cmin, 'cubre_hasta', v_cmax,
    'comision_qr', v_com, 'auditor', aud,
    'cuentas', (SELECT coalesce(jsonb_agg(jsonb_build_object('banco', x.banco, 'cuenta', x.cuenta, 'desde', x.mi, 'hasta', x.ma,
          'saldo', (SELECT saldo FROM banco_movimientos z WHERE z.banco = x.banco AND z.cuenta = x.cuenta ORDER BY fecha DESC, orden DESC, id DESC LIMIT 1))), '[]')
       FROM (SELECT banco, cuenta, min(fecha) mi, max(fecha) ma FROM banco_movimientos GROUP BY 1, 2) x),
    'totales', (SELECT jsonb_build_object('movimientos', count(*), 'creditos', coalesce(sum(greatest(importe, 0)), 0), 'debitos', coalesce(sum(least(importe, 0)), 0),
          'conciliados', count(*) FILTER (WHERE estado = 'conciliado'), 'pendientes', count(*) FILTER (WHERE estado = 'pendiente'),
          'revisados', count(*) FILTER (WHERE estado = 'revisado'),
          'saldo_inicial', (SELECT saldo_inicial FROM banco_dias WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta ORDER BY fecha LIMIT 1),
          'saldo_final', (SELECT saldo_final FROM banco_dias WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta ORDER BY fecha DESC LIMIT 1))
       FROM banco_movimientos WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta),
    'grupos', (SELECT coalesce(jsonb_agg(jsonb_build_object('grupo', grupo, 'cantidad', n, 'creditos', cr, 'debitos', de, 'conciliados', co, 'pendientes', pe) ORDER BY abs(cr) + abs(de) DESC), '[]')
       FROM (SELECT grupo, count(*) n, sum(greatest(importe, 0)) cr, sum(least(importe, 0)) de,
                    count(*) FILTER (WHERE estado <> 'pendiente') co, count(*) FILTER (WHERE estado = 'pendiente') pe
               FROM banco_movimientos WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta GROUP BY 1) g),
    -- cómo se justificó cada cosa
    'vinculos', (SELECT coalesce(jsonb_agg(jsonb_build_object('tipo', t, 'modo', modo, 'movimientos', n, 'importe', imp)), '[]')
       FROM (SELECT t, modo, count(*) n, sum(importe) imp
               FROM (SELECT DISTINCT ON (m.id) k.ref_tipo t, k.modo, m.importe FROM banco_conciliacion k JOIN banco_movimientos m ON m.id = k.banco_mov_id
                      WHERE m.banco = v_banco AND m.fecha BETWEEN v_desde AND v_hasta ORDER BY m.id, k.id) u GROUP BY 1, 2) v),
    -- movimientos del banco que nadie justificó
    'pendientes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'fecha', m.fecha, 'concepto', m.concepto, 'importe', m.importe,
          'grupo', m.grupo, 'subgrupo', m.subgrupo, 'cuit', m.cuit, 'contraparte', m.contraparte,
          'cliente_id', (SELECT id FROM clientes_remito z WHERE z.cuit = m.cuit LIMIT 1)) ORDER BY m.fecha, m.orden), '[]')
       FROM (SELECT * FROM banco_movimientos WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta AND estado = 'pendiente' ORDER BY fecha, orden LIMIT 300) m),
    'revisados', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'fecha', m.fecha, 'concepto', m.concepto, 'importe', m.importe, 'nota', m.nota,
          'por', (SELECT nombre FROM usuarios WHERE id = m.revisado_por)) ORDER BY m.fecha), '[]')
       FROM banco_movimientos m WHERE m.banco = v_banco AND m.fecha BETWEEN v_desde AND v_hasta AND m.estado = 'revisado'),
    -- control cruzado: lo anotado en la plataforma que el banco no respalda (sólo dentro de los días que cubre el extracto)
    'sin_banco', CASE WHEN v_cmin IS NULL THEN '[]'::jsonb ELSE (SELECT coalesce(jsonb_agg(jsonb_build_object('tipo', r.tipo, 'id', r.id, 'fecha', r.fecha, 'importe', r.importe,
          'reciente', r.fecha > v_cmax - 3,
          'detalle', CASE r.tipo
             WHEN 'deposito' THEN (SELECT CASE WHEN d.sale_de_caja THEN 'Depósito de ' || coalesce(f.nombre, 'caja') ELSE 'Pago desde el banco' END
                                     || ' · ' || coalesce(t.nombre, d.destino_texto, 'sin destino') || coalesce(' · ' || d.comprobante, '')
                                    FROM depositos d LEFT JOIN fuentes f ON f.id = d.fuente_id LEFT JOIN terceros t ON t.id = d.tercero_id WHERE d.id = r.id)
             WHEN 'movimiento' THEN (SELECT coalesce(m.imputacion, '') || ' · ' || coalesce(m.concepto, '') FROM movimientos m WHERE m.id = r.id)
             ELSE (SELECT 'Cobranza de ' || cl.nombre FROM cliente_cobranzas cc JOIN clientes_remito cl ON cl.id = cc.cliente_id WHERE cc.id = r.id) END,
          'autor', CASE r.tipo
             WHEN 'deposito' THEN (SELECT autor_json(d.cargado_por, d.lote_id)->>'nombre' FROM depositos d WHERE d.id = r.id)
             WHEN 'movimiento' THEN (SELECT autor_json(m.cargado_por, m.lote_id)->>'nombre' FROM movimientos m WHERE m.id = r.id)
             ELSE (SELECT autor_json(cc.cargado_por, cc.lote_id)->>'nombre' FROM cliente_cobranzas cc WHERE cc.id = r.id) END,
          'movimiento_id', CASE r.tipo WHEN 'deposito' THEN (SELECT movimiento_id FROM depositos WHERE id = r.id)
                                       WHEN 'movimiento' THEN r.id ELSE (SELECT movimiento_id FROM cliente_cobranzas WHERE id = r.id) END)
          ORDER BY r.fecha, r.tipo), '[]') FROM banco_registros(v_cmin, v_cmax) r) END,
    -- ventas con QR y tarjeta: acreditado (neto y bruto) contra lo vendido en los cierres, por día
    'ventas', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', f.fecha::date, 'qr_neto', q.neto, 'qr_bruto', round(q.neto / (1 - v_com / 100), 2),
          'tarjetas', q.tarj, 'vendido_qr', v.qr, 'vendido_tarjeta', v.tarj, 'vendido_transf', v.tr) ORDER BY f.fecha), '[]')
       FROM (SELECT d::date fecha FROM generate_series(v_desde, v_hasta, '1 day') d) f
       LEFT JOIN (SELECT fecha, sum(importe) FILTER (WHERE grupo = 'qr_billeteras') neto, sum(importe) FILTER (WHERE grupo = 'tarjetas') tarj
                    FROM banco_movimientos WHERE banco = v_banco AND fecha BETWEEN v_desde AND v_hasta GROUP BY fecha) q ON q.fecha = f.fecha
       LEFT JOIN (SELECT c.fecha, sum(o.importe) FILTER (WHERE o.medio ILIKE 'QR%') qr, sum(o.importe) FILTER (WHERE o.medio ILIKE 'tarjeta%') tarj,
                         sum(o.importe) FILTER (WHERE o.medio ILIKE 'transf%') tr
                    FROM cierre_cobros o JOIN cierres_turno c ON c.id = o.cierre_id
                   WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta GROUP BY c.fecha) v ON v.fecha = f.fecha
      WHERE q.fecha IS NOT NULL OR v.fecha IS NOT NULL));
END $f$;

-- ===================== acciones sobre la conciliación =====================
-- p: {cliente: {id, cliente_id}} es la cobranza de ese cliente (aprende el CUIT) | {revisado: {id, nota}} | {pendiente: id}
--  | {vincular: {id, ref_tipo, ref_id}} | {desvincular: id} | {avisar: {tipo, id}} al que lo cargó | {conciliar: {banco, desde, hasta}}
CREATE OR REPLACE FUNCTION banco_conciliacion_accion(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; b banco_movimientos; v_r jsonb; v_por int; v_txt text; v_fecha date; v_imp numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  IF NOT (aud OR 'banco' = ANY(pf.formularios) OR 'pagos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;

  IF p ? 'cliente' THEN
    SELECT * INTO b FROM banco_movimientos WHERE id = (p#>>'{cliente,id}')::bigint;
    IF b.id IS NULL OR b.estado <> 'pendiente' OR b.importe <= 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Ese movimiento ya está resuelto'); END IF;
    IF NOT EXISTS (SELECT 1 FROM clientes_remito WHERE id = (p#>>'{cliente,cliente_id}')::int) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el cliente'); END IF;
    PERFORM banco_crear_cobranza(b.id, (p#>>'{cliente,cliente_id}')::int, v_uid, 'manual');
    RETURN jsonb_build_object('ok', true);
  ELSIF p ? 'revisado' THEN
    IF nullif(trim(p#>>'{revisado,nota}'), '') IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Escribí qué es'); END IF;
    UPDATE banco_movimientos SET estado = 'revisado', nota = left(trim(p#>>'{revisado,nota}'), 300), revisado_por = v_uid, revisado_en = now()
     WHERE id = (p#>>'{revisado,id}')::bigint AND estado = 'pendiente';
    RETURN jsonb_build_object('ok', FOUND);
  ELSIF p ? 'pendiente' THEN
    UPDATE banco_movimientos SET estado = 'pendiente', nota = NULL, revisado_por = NULL, revisado_en = NULL WHERE id = (p->>'pendiente')::bigint AND estado = 'revisado';
    RETURN jsonb_build_object('ok', FOUND);
  ELSIF p ? 'vincular' THEN
    SELECT * INTO b FROM banco_movimientos WHERE id = (p#>>'{vincular,id}')::bigint;
    IF b.id IS NULL OR b.estado <> 'pendiente' THEN RETURN jsonb_build_object('ok', false, 'error', 'Ese movimiento ya está resuelto'); END IF;
    IF NOT EXISTS (SELECT 1 FROM banco_registros(b.fecha - 31, b.fecha + 31) r WHERE r.tipo = p#>>'{vincular,ref_tipo}' AND r.id = (p#>>'{vincular,ref_id}')::bigint) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Ese registro no está disponible para emparejar'); END IF;
    INSERT INTO banco_conciliacion(banco_mov_id, ref_tipo, ref_id, modo, creado_por) VALUES (b.id, p#>>'{vincular,ref_tipo}', (p#>>'{vincular,ref_id}')::bigint, 'manual', v_uid);
    UPDATE banco_movimientos SET estado = 'conciliado' WHERE id = b.id;
    IF p#>>'{vincular,ref_tipo}' = 'deposito' THEN UPDATE depositos SET controlado_en = now(), controlado_por = v_uid WHERE id = (p#>>'{vincular,ref_id}')::bigint AND controlado_en IS NULL; END IF;
    RETURN jsonb_build_object('ok', true);
  ELSIF p ? 'desvincular' THEN
    IF EXISTS (SELECT 1 FROM banco_conciliacion WHERE banco_mov_id = (p->>'desvincular')::bigint AND modo = 'creado') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Ese registro lo generó el sistema: anulá el movimiento generado'); END IF;
    DELETE FROM banco_conciliacion WHERE banco_mov_id = (p->>'desvincular')::bigint;
    UPDATE banco_movimientos SET estado = 'pendiente' WHERE id = (p->>'desvincular')::bigint AND grupo NOT IN ('qr_billeteras','tarjetas');
    RETURN jsonb_build_object('ok', true);
  ELSIF p ? 'avisar' THEN
    IF p#>>'{avisar,tipo}' = 'deposito' THEN
      SELECT cargado_por, fecha, importe INTO v_por, v_fecha, v_imp FROM depositos WHERE id = (p#>>'{avisar,id}')::bigint; v_txt := 'El depósito';
    ELSIF p#>>'{avisar,tipo}' = 'movimiento' THEN
      SELECT cargado_por, fecha, importe INTO v_por, v_fecha, v_imp FROM movimientos WHERE id = (p#>>'{avisar,id}')::bigint; v_txt := 'El movimiento';
    ELSE
      SELECT cargado_por, fecha, importe INTO v_por, v_fecha, v_imp FROM cliente_cobranzas WHERE id = (p#>>'{avisar,id}')::bigint; v_txt := 'La cobranza';
    END IF;
    IF v_fecha IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'No se encontró el registro'); END IF;
    PERFORM aviso_crear(NULL, 'banco', v_txt || ' del ' || to_char(v_fecha, 'DD/MM') || ' por $ ' || num_ar(abs(v_imp)) || ' no aparece en el banco',
      coalesce(nullif(trim(p#>>'{avisar,nota}'), ''), 'Revisalo: si está de más, anulalo; si fue a otra cuenta, corregí el destino.') || ' (' || (yo->>'nombre') || ')',
      jsonb_build_object('tipo', p#>>'{avisar,tipo}', 'id', (p#>>'{avisar,id}')::bigint), v_uid, v_por IS NULL, v_por);
    RETURN jsonb_build_object('ok', true);
  ELSIF p ? 'conciliar' THEN
    v_r := '{}';
    SELECT jsonb_object_agg(x.banco || '/' || x.cuenta, banco_conciliar(x.banco, x.cuenta, (p#>>'{conciliar,desde}')::date, (p#>>'{conciliar,hasta}')::date, v_uid))
      INTO v_r FROM (SELECT DISTINCT banco, cuenta FROM banco_movimientos WHERE banco = coalesce(nullif(p#>>'{conciliar,banco}', ''), banco)) x;
    RETURN jsonb_build_object('ok', true, 'resultado', v_r);
  END IF;
  RETURN jsonb_build_object('ok', false, 'error', 'Acción desconocida');
END $f$;

-- ===================== avisos: se suman los movimientos del banco por revisar =====================
CREATE OR REPLACE FUNCTION avisos_json(p_uid int, p_aud boolean, p_forms text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE guardados jsonb; calc jsonb := '[]'; n int; imp numeric; r record;
BEGIN
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'tipo', a.tipo, 'titulo', a.titulo, 'detalle', a.detalle, 'ref', a.ref,
           'de', (SELECT nombre FROM usuarios WHERE id = a.creado_por), 'creado_en', a.creado_en,
           'leido', EXISTS (SELECT 1 FROM avisos_leidos l WHERE l.aviso_id = a.id AND l.usuario_id = p_uid)) ORDER BY a.creado_en DESC), '[]')
    INTO guardados
    FROM (SELECT * FROM avisos a WHERE a.resuelto_en IS NULL AND a.creado_en > now() - interval '30 days'
            AND coalesce(a.creado_por, 0) <> p_uid
            AND (a.para_usuario = p_uid OR a.para_formulario = ANY(p_forms) OR (a.para_auditor AND p_aud))
          ORDER BY a.creado_en DESC LIMIT 60) a;
  IF 'caja' = ANY(p_forms) THEN
    SELECT count(*), sum(t.importe) INTO n, imp FROM cierre_tiradas t JOIN cierres_turno c ON c.id = t.cierre_id
     WHERE t.movimiento_id IS NULL AND c.estado <> 'anulado' AND c.lote_id IS NULL;
    IF n > 0 THEN calc := calc || jsonb_build_object('tipo', 'tiradas', 'titulo', n || ' tirada(s) por recibir en la caja',
      'detalle', 'Total $ ' || num_ar(imp) || '. Están en Caja → Tiradas por recibir.'); END IF;
  END IF;
  IF 'banco' = ANY(p_forms) OR 'pagos' = ANY(p_forms) OR p_aud THEN
    SELECT count(*), sum(importe) INTO n, imp FROM banco_movimientos WHERE estado = 'pendiente';
    IF n > 0 THEN calc := calc || jsonb_build_object('tipo', 'banco', 'titulo', n || ' movimiento(s) del banco por revisar',
      'detalle', 'Neto $ ' || num_ar(imp) || '. Están en Bancos → Conciliación: decí de qué cliente es o qué fue.'); END IF;
  END IF;
  IF 'pagos' = ANY(p_forms) THEN
    SELECT count(*), sum(importe) INTO n, imp FROM depositos WHERE sale_de_caja AND estado = 'confirmado' AND controlado_en IS NULL AND lote_id IS NULL;
    IF n > 0 THEN calc := calc || jsonb_build_object('tipo', 'depositos', 'titulo', n || ' depósito(s) de caja sin controlar en el banco',
      'detalle', 'Total $ ' || num_ar(imp) || '. Se controlan solos al subir el extracto.'); END IF;
  END IF;
  IF 'prestamos' = ANY(p_forms) OR p_aud THEN
    FOR r IN SELECT pm.cheque_vencimiento v, pm.importe, pm.cheque_numero, t.nombre FROM prestamo_movimientos pm
               JOIN prestamos pr ON pr.id = pm.prestamo_id JOIN terceros t ON t.id = pr.tercero_id
              WHERE pm.cheque_estado = 'pendiente' AND pm.anulado_en IS NULL AND pm.cheque_vencimiento <= hoy_ar() + 7
              ORDER BY 1 LIMIT 10 LOOP
      calc := calc || jsonb_build_object('tipo', 'cheque', 'titulo', CASE WHEN r.v < hoy_ar() THEN 'Cheque vencido' ELSE 'Cheque que vence' END ||
        ' el ' || to_char(r.v, 'DD/MM') || ' · ' || r.nombre, 'detalle', '$ ' || num_ar(r.importe) || coalesce(' · N° ' || r.cheque_numero, ''));
    END LOOP;
  END IF;
  RETURN jsonb_build_object('avisos', guardados, 'calculados', calc,
    'sin_leer', (SELECT count(*) FROM jsonb_array_elements(guardados) x WHERE NOT (x->>'leido')::boolean) + jsonb_array_length(calc));
END $f$;

-- ===================== el cierre de turno trae el precio por litro: si cambió, se actualiza solo =====================
CREATE OR REPLACE FUNCTION precio_desde_cierre() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE c cierres_turno; v_actual numeric; v_prod text;
BEGIN
  IF migrando() OR NEW.precio IS NULL OR NEW.precio <= 0 OR NEW.producto_id IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO c FROM cierres_turno WHERE id = NEW.cierre_id;
  IF c.id IS NULL OR c.estado = 'anulado' THEN RETURN NULL; END IF;
  SELECT precio INTO v_actual FROM precios_combustible WHERE producto_id = NEW.producto_id AND desde <= c.fecha
   ORDER BY desde DESC, (turno IS NULL), id DESC LIMIT 1;
  IF v_actual IS NOT NULL AND abs(v_actual - NEW.precio) < 0.01 THEN RETURN NULL; END IF;
  INSERT INTO precios_combustible(producto_id, desde, turno, precio, cargado_por)
    VALUES (NEW.producto_id, c.fecha, c.turno, NEW.precio, c.cargado_por) ON CONFLICT DO NOTHING;
  IF FOUND THEN
    SELECT nombre INTO v_prod FROM productos_combustible WHERE id = NEW.producto_id;
    PERFORM aviso_crear('caja', 'precio', 'Precio nuevo de ' || v_prod || ': $ ' || num_ar(NEW.precio),
      'Lo tomó el sistema del cierre del ' || to_char(c.fecha, 'DD/MM') || ' · ' || c.turno || coalesce(' (antes $ ' || num_ar(v_actual) || ')', '') || '.',
      jsonb_build_object('cierre_id', c.id), c.cargado_por);
    PERFORM aviso_crear('precios', 'precio', 'Precio nuevo de ' || v_prod || ': $ ' || num_ar(NEW.precio),
      'Según el cierre del ' || to_char(c.fecha, 'DD/MM') || ' · ' || c.turno || '. Ya quedó en Precios de combustible.',
      jsonb_build_object('cierre_id', c.id), c.cargado_por);
  END IF;
  RETURN NULL;
END $f$;
DROP TRIGGER IF EXISTS precio_desde_cierre ON cierre_combustible;
CREATE TRIGGER precio_desde_cierre AFTER INSERT ON cierre_combustible FOR EACH ROW EXECUTE FUNCTION precio_desde_cierre();

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION banco_clasificar(text, text, numeric), banco_dia_refrescar(text, text, date, int), banco_registros(date, date),
  banco_crear_cobranza(bigint, int, int, text), banco_conciliar(text, text, date, date, int), banco_movs_cargar(int, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION banco_movs_guardar(text, jsonb), banco_conciliacion(text, jsonb), banco_conciliacion_accion(text, jsonb) TO portal_api;

COMMIT;
