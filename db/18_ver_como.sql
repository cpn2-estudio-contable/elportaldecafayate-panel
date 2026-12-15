-- 18 · El auditor ve la pantalla de carga como la ve cada operario ("Ver como").
-- Sólo lectura de perfil: lo que el auditor cargue mientras mira queda a su nombre.
BEGIN;

CREATE OR REPLACE FUNCTION perfil_carga(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_uid int; pf record; ver jsonb; v_aud_ver boolean;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int; v_aud_ver := aud;
  -- el auditor puede ver la pantalla tal como la ve cada operario: p.como = id del usuario
  IF aud AND nullif(p->>'como', '') IS NOT NULL THEN
    SELECT jsonb_build_object('id', u.id, 'nombre', u.nombre, 'rol', u.rol), r.puede_ver_auditoria INTO ver, v_aud_ver
      FROM usuarios u JOIN roles r ON r.codigo = u.rol WHERE u.id = (p->>'como')::int AND u.activo AND r.puede_cargar;
    IF ver IS NULL THEN v_aud_ver := aud; ELSE v_uid := (ver->>'id')::int; END IF;
  END IF;
  SELECT * INTO pf FROM perfil_de(v_uid, v_aud_ver);
  RETURN jsonb_build_object('ok', true, 'hoy', hoy_ar(), 'auditor', aud, 'viendo_como', ver,
    'usuarios_carga', CASE WHEN aud THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'nombre', u.nombre) ORDER BY u.nombre), '[]')
                    FROM usuarios u JOIN roles r ON r.codigo = u.rol WHERE u.activo AND r.puede_cargar AND NOT r.puede_ver_auditoria) END,
    'formularios', (SELECT coalesce(jsonb_agg(jsonb_build_object('codigo', codigo, 'nombre', nombre, 'descripcion', descripcion) ORDER BY orden), '[]')
                    FROM formularios_carga WHERE codigo = ANY(pf.formularios)),
    'fuentes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'nombre', f.nombre, 'centro', f.centro, 'lleva_saldo', f.lleva_saldo,
                    'saldo', CASE WHEN f.lleva_saldo THEN caja_saldo_al(f.id, hoy_ar() + 1) END) ORDER BY f.id), '[]')
                FROM fuentes f WHERE f.id = ANY(pf.fuentes) AND f.activo),
    'cajas_destino', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY id), '[]')
                FROM fuentes WHERE activo AND tipo = 'caja'),
    'conceptos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'nombre', c.nombre, 'tipo', c.tipo, 'centro', c.centro, 'ayuda', c.ayuda,
                    'pide_observacion', c.pide_observacion, 'pide_comprobante', c.pide_comprobante, 'pide_turno', c.pide_turno,
                    'pide_cliente', c.pide_cliente, 'pide_tercero', c.pide_tercero, 'pide_prestamo', c.pide_prestamo,
                    'pide_destino', c.pide_destino, 'pide_sentido', c.pide_sentido) ORDER BY c.orden, c.nombre), '[]')
                  FROM conceptos_carga c WHERE c.activo AND (v_aud_ver OR c.quien_carga = 'operario')),
    'turnos', param('turnos'),
    'clientes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY nombre), '[]') FROM clientes_remito WHERE activo),
    'playeros', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY nombre), '[]') FROM playeros WHERE activo),
    'terceros', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'tipo', tipo) ORDER BY nombre), '[]') FROM terceros WHERE activo),
    'prestamos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'nombre', t.nombre || ' · ' || pr.descripcion, 'moneda', pr.moneda) ORDER BY t.nombre, pr.fecha), '[]')
                  FROM prestamos pr JOIN terceros t ON t.id = pr.tercero_id WHERE pr.estado = 'vigente'),
    'productos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', pc.id, 'nombre', pc.nombre,
                    'precio', (SELECT precio FROM precios_combustible x WHERE x.producto_id = pc.id ORDER BY desde DESC, id DESC LIMIT 1)) ORDER BY orden), '[]')
                  FROM productos_combustible pc WHERE activo),
    'billetes', '[20000,10000,2000,1000,500,200,100,50,20,10]'::jsonb,
    'tolerancia_caja', param('tolerancia_caja'),
    'avisos_sin_leer', (avisos_json(v_uid, v_aud_ver, pf.formularios)->>'sin_leer')::int);
END $f$;


CREATE OR REPLACE FUNCTION avisos_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; v_otro int; v_aud_otro boolean;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  -- viendo como otro usuario: sus avisos (sin marcarlos como leídos)
  IF aud AND nullif(p->>'como', '') IS NOT NULL THEN
    SELECT u.id, r.puede_ver_auditoria INTO v_otro, v_aud_otro FROM usuarios u JOIN roles r ON r.codigo = u.rol
     WHERE u.id = (p->>'como')::int AND u.activo AND r.puede_cargar;
    IF v_otro IS NOT NULL THEN v_uid := v_otro; aud := v_aud_otro; END IF;
  END IF;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  RETURN jsonb_build_object('ok', true) || avisos_json(v_uid, aud, pf.formularios);
END $f$;


COMMIT;
