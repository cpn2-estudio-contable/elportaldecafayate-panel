-- 15 · Playeros con sus rendiciones por tiradas y cuenta corriente de los clientes con remito.
-- Aditiva e idempotente: crea 2 tablas, una columna, un trigger y 3 funciones. No borra ni cambia datos cargados.
--   * playeros: una ficha por playero. Se crea sola la primera vez que aparece en una tirada (por nombre o alias).
--     Cada tirada queda ligada a su playero (cierre_tiradas.playero_id, lo completa un trigger).
--   * cliente_cobranzas: lo que paga cada cliente que compra con remito. Saldo = remitos de cierres no anulados − cobranzas.
--     Los remitos siguen guardados uno por uno (para avisar duplicados), pero la cuenta se muestra por día y turno.
BEGIN;

CREATE TABLE IF NOT EXISTS playeros (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,                  -- como figura en Z-System (ej. MOYA PABLO)
  alias text[] NOT NULL DEFAULT '{}',
  dni text,
  activo boolean NOT NULL DEFAULT true,
  creado_por int REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE cierre_tiradas ADD COLUMN IF NOT EXISTS playero_id int REFERENCES playeros(id);
CREATE INDEX IF NOT EXISTS cierre_tiradas_playero ON cierre_tiradas(playero_id);

CREATE TABLE IF NOT EXISTS cliente_cobranzas (
  id bigserial PRIMARY KEY,
  cliente_id int NOT NULL REFERENCES clientes_remito(id),
  fecha date NOT NULL,
  importe numeric(16,2) NOT NULL CHECK (importe > 0),
  medio text,                                   -- efectivo, transferencia, cheque...
  detalle text,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  anulado_por int REFERENCES usuarios(id), anulado_en timestamptz
);
CREATE INDEX IF NOT EXISTS cliente_cobranzas_cliente ON cliente_cobranzas(cliente_id, fecha);

-- busca el playero por nombre o alias; si no existe, lo crea
CREATE OR REPLACE FUNCTION playero_resolver(p_texto text, p_usuario int) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$ DECLARE v_id int; k text := txt_clave(p_texto);
BEGIN
  IF k IS NULL THEN RETURN NULL; END IF;
  SELECT id INTO v_id FROM playeros WHERE txt_clave(nombre) = k OR k = ANY (SELECT txt_clave(a) FROM unnest(alias) a) ORDER BY id LIMIT 1;
  IF NOT FOUND THEN
    INSERT INTO playeros(nombre, creado_por) VALUES (left(k, 120), p_usuario) ON CONFLICT (nombre) DO NOTHING RETURNING id INTO v_id;
    IF v_id IS NULL THEN SELECT id INTO v_id FROM playeros WHERE nombre = left(k, 120); END IF;
  END IF;
  RETURN v_id;
END $f$;

CREATE OR REPLACE FUNCTION cierre_tiradas_playero() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
BEGIN
  IF NEW.playero_id IS NULL THEN
    NEW.playero_id := playero_resolver(NEW.empleado, (SELECT cargado_por FROM cierres_turno WHERE id = NEW.cierre_id));
  END IF;
  RETURN NEW;
END $f$;
DROP TRIGGER IF EXISTS cierre_tiradas_playero ON cierre_tiradas;
CREATE TRIGGER cierre_tiradas_playero BEFORE INSERT ON cierre_tiradas FOR EACH ROW EXECUTE FUNCTION cierre_tiradas_playero();

-- tiradas que ya estaban cargadas
UPDATE cierre_tiradas t SET playero_id = playero_resolver(t.empleado, c.cargado_por)
  FROM cierres_turno c WHERE c.id = t.cierre_id AND t.playero_id IS NULL AND txt_clave(t.empleado) IS NOT NULL;

-- Rendiciones por playero y cuentas de clientes. p: {desde, hasta, cliente_id (opcional: movimientos de ese cliente)}
CREATE OR REPLACE FUNCTION playa_cuentas(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_desde date; v_hasta date; v_cli int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_desde := coalesce((p->>'desde')::date, date_trunc('month', hoy_ar())::date); v_hasta := coalesce((p->>'hasta')::date, hoy_ar());
        v_cli := nullif(p->>'cliente_id', '')::int;
  EXCEPTION WHEN others THEN v_desde := date_trunc('month', hoy_ar())::date; v_hasta := hoy_ar(); v_cli := NULL; END;
  IF v_hasta < v_desde OR v_hasta - v_desde > 400 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta,
    -- cada playero: cuánto rindió en tiradas en el período, y el detalle por día y turno
    'playeros', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('playero_id', pl.id, 'playero', pl.nombre, 'turnos', x.turnos,
          'tiradas', x.cant, 'importe', x.imp, 'detalle', x.det) ORDER BY x.imp DESC), '[]')
        FROM playeros pl
        JOIN (SELECT d.playero_id, count(*) turnos, sum(d.cant) cant, sum(d.imp) imp,
                     jsonb_agg(jsonb_build_object('fecha', d.fecha, 'turno', d.turno, 'cierre', d.numero_cierre, 'tiradas', d.cant,
                       'importe', d.imp, 'faltante', d.dif) ORDER BY d.fecha DESC, d.turno DESC) det
                FROM (SELECT t.playero_id, c.fecha, c.turno, c.numero_cierre, count(*) cant, sum(t.importe) imp,
                             min(c.diferencia_caja) dif
                        FROM cierre_tiradas t JOIN cierres_turno c ON c.id = t.cierre_id
                       WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta AND t.playero_id IS NOT NULL
                       GROUP BY 1, 2, 3, 4) d GROUP BY 1) x ON x.playero_id = pl.id),
    -- cada cliente: remitos y cobranzas del período, y saldo a hoy (de todas las fechas)
    'clientes', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('cliente_id', k.id, 'cliente', k.nombre, 'cuit', k.cuit,
          'remitos_periodo', coalesce(r.imp_p, 0), 'turnos_periodo', coalesce(r.turnos_p, 0), 'cobrado_periodo', coalesce(b.imp_p, 0),
          'saldo', coalesce(r.imp, 0) - coalesce(b.imp, 0), 'ultimo_remito', r.ult, 'ultima_cobranza', b.ult)
          ORDER BY coalesce(r.imp, 0) - coalesce(b.imp, 0) DESC, k.nombre), '[]')
        FROM clientes_remito k
        LEFT JOIN (SELECT re.cliente_id, sum(re.importe) imp, max(c.fecha) ult,
                          sum(re.importe) FILTER (WHERE c.fecha BETWEEN v_desde AND v_hasta) imp_p,
                          count(DISTINCT c.id) FILTER (WHERE c.fecha BETWEEN v_desde AND v_hasta) turnos_p
                     FROM cierre_remitos re JOIN cierres_turno c ON c.id = re.cierre_id WHERE c.estado <> 'anulado' GROUP BY 1) r ON r.cliente_id = k.id
        LEFT JOIN (SELECT cliente_id, sum(importe) imp, max(fecha) ult, sum(importe) FILTER (WHERE fecha BETWEEN v_desde AND v_hasta) imp_p
                     FROM cliente_cobranzas WHERE anulado_en IS NULL GROUP BY 1) b ON b.cliente_id = k.id
       WHERE r.cliente_id IS NOT NULL OR b.cliente_id IS NOT NULL OR k.activo),
    -- movimientos de un cliente: un renglón por día y turno (total de sus remitos) y uno por cobranza, con saldo acumulado
    'movimientos', CASE WHEN v_cli IS NULL THEN '[]'::jsonb ELSE (
      SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', m.fecha, 'turno', m.turno, 'tipo', m.tipo, 'detalle', m.detalle,
          'remitos', m.cant, 'debe', m.debe, 'haber', m.haber, 'cobranza_id', m.cob_id, 'saldo', m.saldo)
          ORDER BY m.fecha, m.orden, m.turno), '[]')
        FROM (SELECT m0.*, sum(m0.debe - m0.haber) OVER (ORDER BY m0.fecha, m0.orden, m0.turno ROWS UNBOUNDED PRECEDING) saldo FROM (SELECT c.fecha, c.turno, 'remitos' tipo, 'Cierre N° ' || coalesce(c.numero_cierre, '—') detalle, count(*) cant,
                     sum(re.importe) debe, 0::numeric haber, NULL::bigint cob_id, 0 orden
                FROM cierre_remitos re JOIN cierres_turno c ON c.id = re.cierre_id
               WHERE c.estado <> 'anulado' AND re.cliente_id = v_cli GROUP BY c.id, c.fecha, c.turno, c.numero_cierre
              UNION ALL
              SELECT fecha, NULL, 'cobranza', concat_ws(' · ', medio, detalle), NULL, 0, importe, id, 1
                FROM cliente_cobranzas WHERE cliente_id = v_cli AND anulado_en IS NULL) m0) m) END);
END $f$;

-- registrar (o anular) una cobranza de un cliente. p: {cliente_id, fecha, importe, medio, detalle} o {anular: id}
CREATE OR REPLACE FUNCTION cliente_cobranza(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_uid int; v_fecha date; v_imp numeric; v_id bigint;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  v_uid := (yo->>'id')::int;
  IF p ? 'anular' THEN
    UPDATE cliente_cobranzas SET anulado_por = v_uid, anulado_en = now()
     WHERE id = (p->>'anular')::bigint AND anulado_en IS NULL AND (cargado_por = v_uid OR (yo->>'puede_ver_auditoria')::boolean);
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No encontramos la cobranza (o la cargó otra persona)'); END IF;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'cobranza_anular', p);
    RETURN jsonb_build_object('ok', true);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM clientes_remito WHERE id = (p->>'cliente_id')::int) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el cliente'); END IF;
  BEGIN v_fecha := (p->>'fecha')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
  IF v_fecha IS NULL OR v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha'); END IF;
  v_imp := ia_num(p->'importe');
  IF v_imp IS NULL OR v_imp <= 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el importe'); END IF;
  INSERT INTO cliente_cobranzas(cliente_id, fecha, importe, medio, detalle, cargado_por)
    VALUES ((p->>'cliente_id')::int, v_fecha, round(v_imp, 2), nullif(left(trim(p->>'medio'), 40), ''), nullif(left(trim(p->>'detalle'), 200), ''), v_uid)
    RETURNING id INTO v_id;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'cobranza', p || jsonb_build_object('id', v_id));
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

REVOKE EXECUTE ON FUNCTION playero_resolver(text, int), cierre_tiradas_playero(), playa_cuentas(text, jsonb), cliente_cobranza(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION playa_cuentas(text, jsonb), cliente_cobranza(text, jsonb) TO portal_api;

COMMIT;
