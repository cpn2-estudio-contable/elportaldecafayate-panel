-- CPN² · El Portal de Cafayate · DDJJ Res. 1104 (precios y volúmenes de combustibles, Secretaría de Energía)
-- Migración aditiva: correrla como portal_owner después de 22_conciliacion_tarjetas.sql. Se puede volver a correr.
--
-- Sólo se guardan el CUIT y el número de operador (parametros_carga.ddjj_1104). La declaración y el TXT no se guardan:
-- la pantalla (ddjj.js del sitio) los arma cada mes con los litros y el último precio que devuelve ddjj1104_ver y los
-- impuestos por litro que carga el auditor.

BEGIN;

INSERT INTO parametros_carga(clave, valor, descripcion) VALUES
  ('ddjj_1104', '{"cuit": "30-71473530-2", "operador": ""}', 'DDJJ Res. 1104: CUIT y número de operador que van en el TXT')
ON CONFLICT (clave) DO NOTHING;

-- p: {anio, mes}. Litros del mes = suma de los cierres de turno no anulados.
-- Precio = el del último turno del mes con ventas de ese producto (el turno 3 del último día, si está cargado), en pesos
-- enteros porque el del cierre sale de importe / litros. Sin cierres, el último de la lista de precios hasta ese mes.
CREATE OR REPLACE FUNCTION ddjj1104_ver(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; d1 date; d2 date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN d1 := make_date((p->>'anio')::int, (p->>'mes')::int, 1);
  EXCEPTION WHEN others THEN d1 := NULL; END;
  IF d1 IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  d2 := (d1 + interval '1 month')::date - 1;
  RETURN jsonb_build_object('ok', true, 'config', param('ddjj_1104'), 'hasta', d2,
    'turnos', (SELECT jsonb_build_object('esperados', (d2 - d1 + 1) * 3,
        'con_litros', count(*) FILTER (WHERE EXISTS (SELECT 1 FROM cierre_combustible x WHERE x.cierre_id = c.id)),
        'cargados', count(*))
      FROM cierres_turno c WHERE c.fecha BETWEEN d1 AND d2 AND c.estado <> 'anulado'),
    'productos', (SELECT jsonb_agg(jsonb_build_object('codigo', m.codigo, 'nombre', pc.nombre,
        'litros', (SELECT coalesce(sum(x.litros), 0) FROM cierre_combustible x JOIN cierres_turno c ON c.id = x.cierre_id
                    WHERE x.producto_id = pc.id AND c.estado <> 'anulado' AND c.fecha BETWEEN d1 AND d2),
        'cierre', (SELECT jsonb_build_object('precio', round(x.precio), 'fecha', c.fecha, 'turno', c.turno,
                      'ultimo', c.fecha = d2 AND turno_n(c.turno) = 3)
                     FROM cierre_combustible x JOIN cierres_turno c ON c.id = x.cierre_id
                    WHERE x.producto_id = pc.id AND x.litros > 0 AND x.precio > 0 AND c.estado <> 'anulado' AND c.fecha BETWEEN d1 AND d2
                    ORDER BY c.fecha DESC, turno_n(c.turno) DESC LIMIT 1),
        'lista', (SELECT jsonb_build_object('precio', l.precio, 'fecha', l.desde, 'turno', l.turno)
                    FROM precios_combustible l WHERE l.producto_id = pc.id AND l.desde <= d2
                    ORDER BY l.desde DESC, turno_n(l.turno) DESC NULLS LAST LIMIT 1)) ORDER BY m.orden)
      FROM (VALUES (1, 2, 'Nafta Súper'), (2, 19, 'Gasoil'), (3, 21, 'Gasoil Premium'), (4, 3, 'Nafta Premium')) m(orden, codigo, nombre)
      JOIN productos_combustible pc ON pc.nombre = m.nombre));
END $f$;

-- p: {cuit, operador}
CREATE OR REPLACE FUNCTION ddjj1104_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; c text; o text; dv int; v jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_ver_auditoria')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  c := regexp_replace(coalesce(p->>'cuit', ''), '[-\s.]', '', 'g'); o := trim(coalesce(p->>'operador', ''));
  IF c !~ '^\d{11}$' THEN RETURN jsonb_build_object('ok', false, 'error', 'El CUIT lleva 11 números'); END IF;
  SELECT (11 - sum(substr(c, i, 1)::int * substr('5432765432', i, 1)::int) % 11) % 11 INTO dv FROM generate_series(1, 10) i;
  IF dv <> substr(c, 11, 1)::int THEN RETURN jsonb_build_object('ok', false, 'error', 'El CUIT no es válido: revisá el dígito verificador'); END IF;
  IF o !~ '^\d{1,10}$' THEN RETURN jsonb_build_object('ok', false, 'error', 'El número de operador lleva sólo números'); END IF;
  v := jsonb_build_object('cuit', substr(c, 1, 2) || '-' || substr(c, 3, 8) || '-' || substr(c, 11, 1), 'operador', o);
  UPDATE parametros_carga SET valor = v, actualizado_por = (yo->>'id')::int, actualizado_en = now() WHERE clave = 'ddjj_1104';
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'ddjj_1104_config', v);
  RETURN jsonb_build_object('ok', true, 'config', v);
END $f$;

REVOKE ALL ON FUNCTION ddjj1104_ver(text, jsonb), ddjj1104_guardar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ddjj1104_ver(text, jsonb), ddjj1104_guardar(text, jsonb) TO portal_api;

COMMIT;
