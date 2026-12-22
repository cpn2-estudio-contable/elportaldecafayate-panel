-- 22 · Conciliación de tarjetas por turno: lo que declara la planilla (cierre de turno) contra lo que informa DATAPOS en ese horario.
-- Se guardan SÓLO TOTALES (por turno y por día). Las operaciones se consultan en vivo a la API de DATAPOS (api/conciliacion.js).
--   diferencia  = tarjetas de la planilla − ventas de DATAPOS en la ventana horaria del turno
--   caja real   = diferencia de caja de la planilla − esa diferencia
--     (si el playero declaró $100.000 de más en tarjetas, tenía que rendir $100.000 más de efectivo)
-- La planilla original no se modifica: la corrección queda aparte, con quién, cuándo y por qué.
-- Turnos: T1 = 22 a 06 (lleva la fecha del día en que termina), T2 = 06 a 14, T3 = 14 a 22.
-- Los cierres migrados de las planillas viejas (T1 mañana, T2 tarde, T3 noche) no se renombran: se ubican por su horario.
-- Aditiva e idempotente. Correr como portal_owner después de 21_datapos.sql.
BEGIN;

-- ===================== turnos y parámetros =====================
UPDATE parametros_carga SET valor = '["Turno 1 (noche)","Turno 2 (mañana)","Turno 3 (tarde)"]' WHERE clave = 'turnos';
UPDATE parametros_carga SET valor = '["22:00","06:00","14:00"]' WHERE clave = 'inicio_turnos';
INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('tolerancia_tarjetas', '500', 'Diferencia ($) entre las tarjetas de la planilla y DATAPOS que se toma como conciliada')
ON CONFLICT (clave) DO NOTHING;

INSERT INTO formularios_carga(codigo, nombre, descripcion, orden) VALUES
  ('conc', 'Conciliación de tarjetas', 'Tarjetas de cada planilla contra DATAPOS, efectivo real del turno y cruce con el banco', 28)
ON CONFLICT (codigo) DO NOTHING;
-- la ve quien hace el seguimiento de cobros (Viviana); el auditor ve todos los formularios
UPDATE perfiles_carga SET formularios = formularios || 'conc'::text WHERE 'seg' = ANY(formularios) AND NOT 'conc' = ANY(formularios);

-- ===================== totales de DATAPOS =====================
CREATE TABLE IF NOT EXISTS datapos_turnos (
  franja timestamp PRIMARY KEY,                 -- inicio teórico del turno: 22:00, 06:00 o 14:00 (hora argentina)
  desde timestamp NOT NULL, hasta timestamp NOT NULL,   -- ventana usada: la del cierre si está cargado
  total numeric(16,2) NOT NULL, cantidad int NOT NULL,
  arancel numeric(16,2) NOT NULL DEFAULT 0,
  ajustes numeric(16,2) NOT NULL DEFAULT 0,     -- importes negativos (devoluciones y ajustes): no son ventas del turno
  marcas jsonb NOT NULL DEFAULT '[]',           -- [{marca, total, cantidad}]
  actualizado timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS datapos_dias (
  fecha date PRIMARY KEY,
  extracciones numeric(16,2),                   -- Payway sin hora ni terminal: extracciones de efectivo con tarjeta
  sin_hora numeric(16,2), sin_hora_cant int,    -- otras ventas sin hora informada: no se pueden asignar a un turno
  transferencias_neto numeric(16,2),            -- transferencias y QR que se acreditan ese día en el banco, netas de arancel
  actualizado timestamptz,
  pagos_actualizado timestamptz
);

-- ===================== qué se resolvió de cada planilla =====================
CREATE TABLE IF NOT EXISTS conciliacion_turnos (
  cierre_id bigint PRIMARY KEY REFERENCES cierres_turno(id) ON DELETE CASCADE,
  estado text NOT NULL CHECK (estado IN ('corregido','justificado')),
  planilla_tarjetas numeric(16,2) NOT NULL,     -- los totales al momento de resolver
  datapos_total numeric(16,2) NOT NULL,
  tarjetas_ok numeric(16,2) NOT NULL,           -- total de tarjetas que vale
  diferencia_caja numeric(16,2),                -- faltante (−) o sobrante (+) según la planilla
  diferencia_real numeric(16,2),                -- el real, con las tarjetas corregidas
  nota text,
  resuelto_por int NOT NULL REFERENCES usuarios(id),
  resuelto_en timestamptz NOT NULL DEFAULT now()
);

-- ===================== utilidades =====================
-- inicio teórico del turno de un cierre: por la hora del PDF; si no la tiene, por el nombre del turno
CREATE OR REPLACE FUNCTION cierre_franja(p_fecha date, p_turno text, p_desde timestamp) RETURNS timestamp
LANGUAGE sql IMMUTABLE AS $f$
  SELECT CASE
    WHEN p_desde IS NOT NULL THEN date_bin('8 hours', p_desde + interval '4 hours', timestamp '2026-01-01 06:00')
    WHEN p_turno ~* 'mañana' THEN p_fecha + interval '6 hours'
    WHEN p_turno ~* 'tarde' THEN p_fecha + interval '14 hours'
    WHEN p_turno ~* 'noche' AND p_turno ~ '3' THEN p_fecha + interval '22 hours'     -- planillas viejas: T3 noche arranca a las 22 de ese día
    WHEN p_turno ~ '1' THEN p_fecha - interval '2 hours'
    WHEN p_turno ~ '2' THEN p_fecha + interval '6 hours'
    WHEN p_turno ~ '3' THEN p_fecha + interval '14 hours' END
$f$;

CREATE OR REPLACE FUNCTION conc_permiso(p_token text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; pf record;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN NULL; END IF;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, (yo->>'puede_ver_auditoria')::boolean);
  RETURN CASE WHEN 'conc' = ANY(pf.formularios) THEN yo END;
END $f$;

-- turnos de un período con su planilla y su ventana. El cambio de turno real sale del "Desde/Hasta" del PDF:
-- así las ventanas quedan pegadas y ninguna venta se pierde ni se cuenta dos veces.
CREATE OR REPLACE FUNCTION conc_base(p_desde date, p_hasta date)
RETURNS TABLE(franja timestamp, fecha date, n int, v_desde timestamp, v_hasta timestamp, cierre_id bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH f AS (SELECT g AS franja FROM generate_series(p_desde - interval '10 hours', p_hasta + interval '22 hours', interval '8 hours') g),
  c AS (SELECT DISTINCT ON (x.fr) x.* FROM (
          SELECT cierre_franja(t.fecha, t.turno, t.desde) fr, t.id, t.desde, t.hasta FROM cierres_turno t
           WHERE t.estado <> 'anulado' AND t.fecha BETWEEN p_desde - 2 AND p_hasta + 2) x ORDER BY x.fr, x.id DESC),
  b AS (SELECT f.franja, c.id, c.desde, lag(c.hasta) OVER (ORDER BY f.franja) h_ant FROM f LEFT JOIN c ON c.fr = f.franja),
  i AS (SELECT b.franja, b.id, CASE WHEN abs(extract(epoch FROM b.desde - b.franja)) <= 10800 THEN b.desde
                                    WHEN abs(extract(epoch FROM b.h_ant - b.franja)) <= 10800 THEN b.h_ant ELSE b.franja END ini FROM b),
  v AS (SELECT i.*, lead(i.ini) OVER (ORDER BY i.franja) fin FROM i)
  SELECT v.franja, (v.franja + interval '2 hours')::date, 1 + extract(hour FROM v.franja + interval '2 hours')::int / 8, v.ini, v.fin, v.id
    FROM v WHERE v.franja >= p_desde - interval '2 hours' AND v.franja < p_hasta + interval '22 hours'
$f$;

-- ===================== lo que pide el Worker para consultar DATAPOS =====================
-- p: {desde, hasta} (días) o {franja}. Devuelve las ventanas de los turnos ya terminados (o en curso, si se pide la franja)
CREATE OR REPLACE FUNCTION conc_ventanas(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE d date; h date; fr timestamp; ahora timestamp := now() AT TIME ZONE 'America/Argentina/Buenos_Aires';
BEGIN
  IF conc_permiso(p_token) IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN
    fr := (p->>'franja')::timestamp;
    d := coalesce((fr + interval '2 hours')::date, (p->>'desde')::date); h := coalesce((fr + interval '2 hours')::date, (p->>'hasta')::date);
  EXCEPTION WHEN others THEN d := NULL; END;
  IF d IS NULL OR h IS NULL OR h < d OR h - d > 31 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá las fechas'); END IF;
  RETURN jsonb_build_object('ok', true, 'hoy', hoy_ar(), 'turnos', (SELECT coalesce(jsonb_agg(jsonb_build_object('franja', to_char(b.franja, 'YYYY-MM-DD HH24:MI:SS'),
      'desde', to_char(b.v_desde, 'YYYY-MM-DD HH24:MI:SS'), 'hasta', to_char(b.v_hasta, 'YYYY-MM-DD HH24:MI:SS'), 'fecha', b.fecha) ORDER BY b.franja), '[]')
    FROM conc_base(d, h) b WHERE (fr IS NULL AND b.v_hasta <= ahora) OR b.franja = fr));
END $f$;

-- guarda los totales que calculó el Worker: {turnos:[{franja, desde, hasta, total, cantidad, arancel, ajustes, marcas}],
--   dias:[{fecha, extracciones, sin_hora, sin_hora_cant}], pagos:[{fecha, transferencias_neto}]}
CREATE OR REPLACE FUNCTION conc_totales_guardar(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
BEGIN
  INSERT INTO datapos_turnos(franja, desde, hasta, total, cantidad, arancel, ajustes, marcas, actualizado)
    SELECT x.franja, x.desde, x.hasta, x.total, x.cantidad, x.arancel, x.ajustes, x.marcas, now()
      FROM jsonb_to_recordset(coalesce(p->'turnos', '[]')) AS x(franja timestamp, desde timestamp, hasta timestamp, total numeric, cantidad int, arancel numeric, ajustes numeric, marcas jsonb)
  ON CONFLICT (franja) DO UPDATE SET desde = EXCLUDED.desde, hasta = EXCLUDED.hasta, total = EXCLUDED.total, cantidad = EXCLUDED.cantidad,
    arancel = EXCLUDED.arancel, ajustes = EXCLUDED.ajustes, marcas = EXCLUDED.marcas, actualizado = now();
  INSERT INTO datapos_dias(fecha, extracciones, sin_hora, sin_hora_cant, actualizado)
    SELECT x.fecha, x.extracciones, x.sin_hora, x.sin_hora_cant, now()
      FROM jsonb_to_recordset(coalesce(p->'dias', '[]')) AS x(fecha date, extracciones numeric, sin_hora numeric, sin_hora_cant int)
  ON CONFLICT (fecha) DO UPDATE SET extracciones = EXCLUDED.extracciones, sin_hora = EXCLUDED.sin_hora, sin_hora_cant = EXCLUDED.sin_hora_cant, actualizado = now();
  INSERT INTO datapos_dias(fecha, transferencias_neto, pagos_actualizado)
    SELECT x.fecha, x.transferencias_neto, now() FROM jsonb_to_recordset(coalesce(p->'pagos', '[]')) AS x(fecha date, transferencias_neto numeric)
  ON CONFLICT (fecha) DO UPDATE SET transferencias_neto = EXCLUDED.transferencias_neto, pagos_actualizado = now();
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ===================== planilla contra DATAPOS, turno por turno =====================
CREATE OR REPLACE FUNCTION conc_filas(p_desde date, p_hasta date) RETURNS TABLE(franja timestamp, fecha date, n int, cierre_id bigint, estado text, fila jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH tol AS (SELECT coalesce((param('tolerancia_tarjetas'))::text::numeric, 500) t, now() AT TIME ZONE 'America/Argentina/Buenos_Aires' ahora),
  a AS (
    SELECT b.*, c.turno, c.numero_cierre, c.responsable, c.empleados, c.diferencia_caja, c.carga_manual,
           c.efectivo_declarado, coalesce(c.efectivo_esperado, c.efectivo_declarado - c.diferencia_caja) esperado, coalesce(c.total_tiradas, 0) tiradas,
           CASE WHEN c.id IS NOT NULL THEN coalesce(o.tarj, 0) END planilla, coalesce(o.ext, 0) ext, u.nombre por,
           d.total dp, d.cantidad, d.arancel, d.ajustes, d.marcas, d.actualizado,
           (d.franja IS NULL OR d.desde <> b.v_desde OR d.hasta <> b.v_hasta
             OR d.actualizado < least(now() - interval '30 minutes', (b.franja + interval '5 days') AT TIME ZONE 'America/Argentina/Buenos_Aires')) viejo,
           -- si buena parte del día vino sin hora, DATAPOS no se puede partir por turno (pasaba con Payway hasta el 25/11/2026)
           coalesce(dd.sin_hora, 0) + coalesce(dd.extracciones, 0) >
             0.25 * (coalesce(dd.sin_hora, 0) + coalesce(dd.extracciones, 0) + coalesce(sum(d.total) OVER (PARTITION BY b.fecha), 0)) sin_partir,
           r.estado r_estado, r.tarjetas_ok, r.nota, r.resuelto_en, r.planilla_tarjetas r_planilla, r.datapos_total r_dp, ru.nombre r_por
      FROM conc_base(p_desde, p_hasta) b
      LEFT JOIN cierres_turno c ON c.id = b.cierre_id
      LEFT JOIN usuarios u ON u.id = c.cargado_por
      LEFT JOIN LATERAL (SELECT sum(k.importe) FILTER (WHERE coalesce(k.detalle, '') !~* 'extracci|ext\.? *efe') tarj,
                                sum(k.importe) FILTER (WHERE coalesce(k.detalle, '') ~* 'extracci|ext\.? *efe') ext
                           FROM cierre_cobros k WHERE k.cierre_id = c.id AND k.medio ~* '^(tarjeta|qr|transferencia)') o ON true
      LEFT JOIN datapos_turnos d ON d.franja = b.franja
      LEFT JOIN datapos_dias dd ON dd.fecha = b.fecha
      LEFT JOIN conciliacion_turnos r ON r.cierre_id = c.id
      LEFT JOIN usuarios ru ON ru.id = r.resuelto_por
     WHERE b.v_hasta <= (SELECT ahora FROM tol)),
  e AS (
    SELECT a.*, a.planilla - a.dp dif, CASE
        WHEN a.cierre_id IS NULL THEN 'sin_planilla'
        WHEN a.dp IS NULL THEN 'sin_datapos'
        WHEN a.r_estado IS NOT NULL THEN a.r_estado
        WHEN abs(a.planilla - a.dp) <= tol.t THEN 'concilia'
        WHEN a.sin_partir THEN 'sin_hora'
        ELSE 'diferencia' END est
      FROM a, tol)
  SELECT e.franja, e.fecha, e.n, e.cierre_id, e.est, jsonb_build_object('franja', to_char(e.franja, 'YYYY-MM-DD HH24:MI:SS'), 'fecha', e.fecha, 'n', e.n,
    'desde', to_char(e.v_desde, 'YYYY-MM-DD HH24:MI:SS'), 'hasta', to_char(e.v_hasta, 'YYYY-MM-DD HH24:MI:SS'),
    'estado', e.est, 'viejo', e.viejo, 'cierre_id', e.cierre_id, 'turno_planilla', e.turno, 'numero_cierre', e.numero_cierre,
    'responsable', e.responsable, 'empleados', e.empleados, 'cargado_por', e.por, 'manual', e.carga_manual,
    'planilla', e.planilla, 'extracciones', e.ext, 'datapos', e.dp, 'cantidad', e.cantidad, 'arancel', e.arancel, 'ajustes', e.ajustes, 'marcas', e.marcas,
    'actualizado', e.actualizado, 'diferencia', e.dif,
    'esperado', e.esperado + e.tiradas, 'rendido', e.efectivo_declarado + e.tiradas, 'caja', e.diferencia_caja,
    -- resuelto: con lo que se decidió; con diferencia: cómo quedaría si vale DATAPOS
    'caja_real', CASE WHEN e.r_estado IS NOT NULL THEN e.diferencia_caja - (e.planilla - e.tarjetas_ok)
                      WHEN e.est = 'diferencia' THEN e.diferencia_caja - e.dif ELSE e.diferencia_caja END,
    'tarjetas_ok', e.tarjetas_ok, 'nota', e.nota, 'resuelto_por', e.r_por, 'resuelto_en', e.resuelto_en,
    'cambio_despues', e.r_estado IS NOT NULL AND (abs(e.r_dp - e.dp) > 1 OR abs(e.r_planilla - e.planilla) > 1))
  FROM e
$f$;

-- p: {desde, hasta} (por defecto, los últimos 7 días)
CREATE OR REPLACE FUNCTION conciliacion_ver(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; d date; h date;
BEGIN
  yo := conc_permiso(p_token);
  IF yo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN h := coalesce((p->>'hasta')::date, hoy_ar()); d := coalesce((p->>'desde')::date, h - 6);
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá las fechas'); END;
  IF h < d OR h - d > 92 THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí un período de hasta 3 meses'); END IF;
  RETURN (WITH f AS MATERIALIZED (SELECT * FROM conc_filas(d, h + 1))
    SELECT jsonb_build_object('ok', true, 'desde', d, 'hasta', h, 'auditor', (yo->>'puede_ver_auditoria')::boolean,
      'tolerancia', param('tolerancia_tarjetas'),
      'turnos', (SELECT coalesce(jsonb_agg(f.fila ORDER BY f.franja DESC), '[]') FROM f WHERE f.fecha <= h),
      'dias', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', x.fecha, 'extracciones', x.extracciones, 'sin_hora', x.sin_hora, 'sin_hora_cant', x.sin_hora_cant,
                   -- las de la noche van con el día en que arranca el turno: así las informa Payway
                   'ext_planilla', (SELECT coalesce(sum((f.fila->>'extracciones')::numeric), 0) FROM f WHERE f.franja::date = x.fecha))), '[]')
                 FROM datapos_dias x WHERE x.fecha BETWEEN d AND h AND x.actualizado IS NOT NULL),
      'refrescar', (SELECT coalesce(jsonb_agg(DISTINCT f.fecha), '[]') FROM f WHERE f.fecha <= h AND (f.fila->>'viejo')::boolean)));
END $f$;

-- ===================== resolver una diferencia =====================
-- p: {corregir: {cierre_id, tarjetas, nota}} | {justificar: {cierre_id, nota}} | {reabrir: cierre_id}
CREATE OR REPLACE FUNCTION conciliacion_accion(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_uid int; v_id bigint; v_acc text; x jsonb; c cierres_turno; r jsonb; v_ok numeric; v_real numeric; v_nota text; fr timestamp; v_dia date;
BEGIN
  yo := conc_permiso(p_token);
  IF yo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_uid := (yo->>'id')::int;
  v_acc := CASE WHEN p ? 'corregir' THEN 'corregido' WHEN p ? 'justificar' THEN 'justificado' WHEN p ? 'reabrir' THEN 'reabrir' END;
  IF v_acc IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Acción desconocida'); END IF;
  IF v_acc = 'reabrir' THEN
    DELETE FROM conciliacion_turnos WHERE cierre_id = (p->>'reabrir')::bigint RETURNING to_jsonb(conciliacion_turnos.*) INTO r;
    IF r IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Ese turno no estaba resuelto'); END IF;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'conciliacion_reabrir', r);
    UPDATE avisos SET resuelto_en = now() WHERE tipo = 'conciliacion' AND ref->>'cierre_id' = p->>'reabrir' AND resuelto_en IS NULL;
    RETURN jsonb_build_object('ok', true);
  END IF;
  x := coalesce(p->'corregir', p->'justificar'); v_id := (x->>'cierre_id')::bigint; v_nota := nullif(left(trim(x->>'nota'), 500), '');
  SELECT * INTO c FROM cierres_turno WHERE id = v_id AND estado <> 'anulado';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No encontramos ese cierre'); END IF;
  fr := cierre_franja(c.fecha, c.turno, c.desde); v_dia := (fr + interval '2 hours')::date;
  SELECT f.fila INTO r FROM conc_filas(v_dia, v_dia) f WHERE f.cierre_id = v_id;
  IF r IS NULL OR r->>'datapos' IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Todavía no están los datos de DATAPOS de ese turno. Tocá "Actualizar".'); END IF;
  IF v_acc = 'corregido' THEN
    v_ok := coalesce(ia_num(x->'tarjetas'), (r->>'datapos')::numeric);
    IF v_ok < 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el total de tarjetas'); END IF;
    IF abs(v_ok - (r->>'datapos')::numeric) > 1 AND v_nota IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error', 'El total es distinto al de DATAPOS: explicá por qué en la nota'); END IF;
  ELSE
    v_ok := (r->>'planilla')::numeric;
    IF v_nota IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Explicá por qué la planilla está bien'); END IF;
  END IF;
  v_real := c.diferencia_caja - ((r->>'planilla')::numeric - v_ok);
  INSERT INTO conciliacion_turnos(cierre_id, estado, planilla_tarjetas, datapos_total, tarjetas_ok, diferencia_caja, diferencia_real, nota, resuelto_por)
    VALUES (v_id, v_acc, (r->>'planilla')::numeric, (r->>'datapos')::numeric, v_ok, c.diferencia_caja, v_real, v_nota, v_uid)
  ON CONFLICT (cierre_id) DO UPDATE SET estado = EXCLUDED.estado, planilla_tarjetas = EXCLUDED.planilla_tarjetas, datapos_total = EXCLUDED.datapos_total,
    tarjetas_ok = EXCLUDED.tarjetas_ok, diferencia_caja = EXCLUDED.diferencia_caja, diferencia_real = EXCLUDED.diferencia_real, nota = EXCLUDED.nota,
    resuelto_por = EXCLUDED.resuelto_por, resuelto_en = now();
  UPDATE avisos SET resuelto_en = now() WHERE tipo = 'conciliacion' AND ref->>'cierre_id' = v_id::text AND resuelto_en IS NULL;
  -- a la caja le llega el efectivo real del turno, para hablarlo con el playero
  IF v_acc = 'corregido' THEN
    PERFORM aviso_crear('caja', 'conciliacion', 'Planilla corregida: ' || to_char(v_dia, 'DD/MM') || ' · Turno ' || (r->>'n') || coalesce(' · N° ' || c.numero_cierre, ''),
      'Tarjetas declaradas $ ' || num_ar((r->>'planilla')::numeric) || ', reales $ ' || num_ar(v_ok) ||
      coalesce('. Caja del turno: ' || CASE WHEN v_real < 0 THEN 'faltan' ELSE 'sobran' END || ' $ ' || num_ar(abs(v_real)), '') || coalesce('. ' || v_nota, ''),
      jsonb_build_object('cierre_id', v_id), v_uid, true);
  END IF;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'conciliacion_' || v_acc,
    jsonb_build_object('cierre', v_id, 'planilla', r->'planilla', 'datapos', r->'datapos', 'vale', v_ok, 'caja', c.diferencia_caja, 'caja_real', v_real, 'nota', v_nota));
  RETURN jsonb_build_object('ok', true, 'diferencia_real', v_real);
END $f$;

-- ===================== DATAPOS contra el banco (totales por día) =====================
-- El banco acredita fines de semana y feriados juntos: lo informado por DATAPOS se suma al siguiente día con extracto.
-- Mercado Pago queda afuera (se acredita en su propia cuenta). p: {desde, hasta}
CREATE OR REPLACE FUNCTION conciliacion_banco(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE d date; h date; d0 date; v_cuit text := coalesce(param('cuit_empresa') #>> '{}', '-');
BEGIN
  IF conc_permiso(p_token) IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN d := coalesce((p->>'desde')::date, date_trunc('month', hoy_ar())::date); h := least(coalesce((p->>'hasta')::date, hoy_ar()), hoy_ar());
  EXCEPTION WHEN others THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá las fechas'); END;
  IF h < d OR h - d > 92 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  -- lo del fin de semana anterior se acredita con el primer día hábil del período
  SELECT coalesce((SELECT max(fecha) FROM banco_movimientos WHERE banco = 'macro' AND fecha BETWEEN d - 5 AND d - 1),
                  (SELECT max(g)::date FROM generate_series(d - 5, d - 1, interval '1 day') g WHERE extract(isodow FROM g) < 6)) + 1 INTO d0;
  RETURN (
    WITH bd AS (SELECT DISTINCT fecha FROM banco_movimientos WHERE banco = 'macro' AND fecha BETWEEN d AND h),
    e AS (SELECT g::date f, (SELECT x.transferencias_neto FROM datapos_dias x WHERE x.fecha = g::date) tr,
                 (SELECT sum(l.total_acreditado) FROM datapos_liquidaciones l WHERE l.fecha = g::date AND l.marca <> 'MERCADOPAGO' AND l.tarjeta <> 'TRANSFERENCIA') tj
            FROM generate_series(d0, h, interval '1 day') g),
    r AS (SELECT (SELECT min(bd.fecha) FROM bd WHERE bd.fecha >= e.f) dia, min(e.f) FILTER (WHERE e.tr IS NOT NULL OR e.tj IS NOT NULL) desde, sum(e.tr) tr, sum(e.tj) tj FROM e GROUP BY 1),
    b AS (SELECT m.fecha, sum(m.importe) FILTER (WHERE m.grupo = 'qr_billeteras' AND NOT propia) qr, sum(m.importe) FILTER (WHERE m.grupo = 'tarjetas') tj,
                 sum(m.importe) FILTER (WHERE m.grupo = 'qr_billeteras' AND propia) propias
            FROM (SELECT x.*, x.concepto LIKE 'TRANSF:%' || v_cuit AND x.importe % 1000 = 0 propia   -- pase redondo desde otra cuenta de la empresa (Mercado Pago)
                    FROM banco_movimientos x WHERE x.banco = 'macro' AND x.fecha BETWEEN d AND h) m GROUP BY 1)
    SELECT jsonb_build_object('ok', true, 'desde', d, 'hasta', h,
      'dias', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', r.dia, 'desde', r.desde, 'dp_transf', r.tr, 'dp_tarjetas', r.tj,
                  'bco_transf', b.qr, 'bco_tarjetas', b.tj, 'propias', b.propias) ORDER BY r.dia), '[]') FROM r JOIN b ON b.fecha = r.dia),
      'sin_extracto', (SELECT jsonb_build_object('desde', r.desde, 'dp_transf', r.tr, 'dp_tarjetas', r.tj) FROM r WHERE r.dia IS NULL),
      'refrescar', (SELECT coalesce(jsonb_agg(g::date ORDER BY g), '[]') FROM generate_series(d0, h, interval '1 day') g
          LEFT JOIN datapos_dias x ON x.fecha = g::date
         WHERE x.pagos_actualizado IS NULL OR x.pagos_actualizado < least(now() - interval '6 hours', (g::date + 7)::timestamptz))));
END $f$;

-- ===================== historia: totales a partir de lo que ya se había traído de DATAPOS =====================
INSERT INTO datapos_turnos(franja, desde, hasta, total, cantidad, arancel, ajustes, marcas, actualizado)
SELECT x.franja, x.franja, x.franja + interval '8 hours', sum(x.t), sum(x.c), sum(x.a), sum(x.aj),
       coalesce(jsonb_agg(jsonb_build_object('marca', x.m, 'total', x.t, 'cantidad', x.c) ORDER BY x.t DESC) FILTER (WHERE x.c > 0), '[]'), max(x.act)
  FROM (SELECT date_bin('8 hours', fecha_venta, timestamp '2026-01-01 06:00') franja, CASE WHEN marca = 'FIRSTDATA' THEN 'FISERV' ELSE marca END m,
               coalesce(sum(importe) FILTER (WHERE importe > 0), 0) t, count(*) FILTER (WHERE importe > 0) c, coalesce(sum(arancel) FILTER (WHERE importe > 0), 0) a,
               coalesce(sum(importe) FILTER (WHERE importe <= 0), 0) aj, max(actualizado) act
          FROM datapos_operaciones WHERE fecha_venta::time <> '00:00' AND fecha_venta >= '2026-10-01' GROUP BY 1, 2) x
 WHERE (x.franja + interval '8 hours') AT TIME ZONE 'America/Argentina/Buenos_Aires' < x.act
 GROUP BY 1
ON CONFLICT (franja) DO NOTHING;

INSERT INTO datapos_dias(fecha, extracciones, sin_hora, sin_hora_cant, actualizado)
SELECT g::date, coalesce(sum(o.importe) FILTER (WHERE o.marca = 'PRISMA' AND coalesce(o.terminal, '') = ''), 0),
       coalesce(sum(o.importe) FILTER (WHERE NOT (o.marca = 'PRISMA' AND coalesce(o.terminal, '') = '')), 0),
       count(o.id) FILTER (WHERE NOT (o.marca = 'PRISMA' AND coalesce(o.terminal, '') = '')), (SELECT max(actualizado) FROM datapos_operaciones)
  FROM generate_series(date '2026-10-01', (SELECT max(fecha_venta)::date - 1 FROM datapos_operaciones), interval '1 day') g
  LEFT JOIN datapos_operaciones o ON o.fecha_venta = g AND o.importe > 0
 GROUP BY 1
ON CONFLICT (fecha) DO NOTHING;

UPDATE datapos_dias d SET transferencias_neto = coalesce((SELECT sum(o.importe - coalesce(o.arancel, 0)) FROM datapos_operaciones o
         WHERE o.fecha_pago = d.fecha AND o.tarjeta = 'TRANSFERENCIA' AND o.marca <> 'MERCADOPAGO'), 0), pagos_actualizado = d.actualizado
 WHERE d.pagos_actualizado IS NULL AND d.actualizado IS NOT NULL;

-- ===================== permisos =====================
REVOKE ALL ON FUNCTION cierre_franja(date, text, timestamp), conc_permiso(text), conc_base(date, date), conc_filas(date, date), conc_ventanas(text, jsonb),
  conc_totales_guardar(jsonb), conciliacion_ver(text, jsonb), conciliacion_accion(text, jsonb), conciliacion_banco(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION conc_ventanas(text, jsonb), conc_totales_guardar(jsonb), conciliacion_ver(text, jsonb), conciliacion_accion(text, jsonb),
  conciliacion_banco(text, jsonb) TO portal_api;

COMMIT;
