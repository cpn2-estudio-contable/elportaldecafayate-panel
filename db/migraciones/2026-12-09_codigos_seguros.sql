-- Códigos de 6 dígitos con generador criptográfico (pgcrypto) en vez de random(),
-- y límite de 3 pedidos de recuperación por hora por usuario (evita mandar mails sin parar).

CREATE OR REPLACE FUNCTION public.codigo_6() RETURNS text LANGUAGE sql VOLATILE SET search_path TO 'public' AS $$
  SELECT lpad(((('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
$$;

ALTER TABLE recuperaciones ADD COLUMN IF NOT EXISTS creado_en timestamptz NOT NULL DEFAULT now();

CREATE OR REPLACE FUNCTION public.auth_recuperar_pedir(p_dni text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE u usuarios; v_codigo text; v_recientes int;
BEGIN
  SELECT * INTO u FROM usuarios WHERE dni = p_dni AND activo;
  IF NOT FOUND OR u.email IS NULL OR NOT u.email_verificado THEN
    RETURN jsonb_build_object('ok', true, 'enviar', false, 'sin_mail', FOUND);
  END IF;
  SELECT count(*) INTO v_recientes FROM recuperaciones
    WHERE usuario_id = u.id AND creado_en > now() - interval '1 hour';
  IF v_recientes >= 3 THEN
    INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'recuperacion_limite');
    RETURN jsonb_build_object('ok', true, 'enviar', false);   -- misma respuesta: no se revela nada
  END IF;
  v_codigo := codigo_6();
  UPDATE recuperaciones SET usado = true WHERE usuario_id = u.id AND NOT usado;
  INSERT INTO recuperaciones(usuario_id, codigo_hash, expira_en)
    VALUES (u.id, crypt(v_codigo, gen_salt('bf', 8)), now() + interval '15 minutes');
  INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'recuperacion_pedida');
  RETURN jsonb_build_object('ok', true, 'enviar', true, 'email', u.email, 'email_mascara', mail_mascara(u.email),
    'nombre', u.nombre, 'codigo', v_codigo);
END $function$;

CREATE OR REPLACE FUNCTION public.auth_mail_registrar(p_token text, p_email text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE yo jsonb; v_email text := lower(trim(p_email)); v_codigo text; v_recientes int;
BEGIN
  yo := auth_sesion(p_token);
  IF yo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sesión vencida'); END IF;
  IF NOT mail_valido(v_email) THEN RETURN jsonb_build_object('ok', false, 'error', 'Ese mail no tiene un formato válido'); END IF;
  IF EXISTS (SELECT 1 FROM usuarios WHERE lower(email) = v_email AND email_verificado AND id <> (yo->>'id')::int) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ese mail ya está registrado por otro usuario');
  END IF;
  SELECT count(*) INTO v_recientes FROM verificaciones_mail
    WHERE usuario_id = (yo->>'id')::int AND creado_en > now() - interval '1 hour';
  IF v_recientes >= 5 THEN RETURN jsonb_build_object('ok', false, 'error', 'Pediste muchos códigos. Probá en una hora.'); END IF;
  v_codigo := codigo_6();
  UPDATE verificaciones_mail SET usado = true WHERE usuario_id = (yo->>'id')::int AND NOT usado;
  INSERT INTO verificaciones_mail(usuario_id, email, codigo_hash, expira_en)
    VALUES ((yo->>'id')::int, v_email, crypt(v_codigo, gen_salt('bf', 8)), now() + interval '30 minutes');
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'mail_registrado', jsonb_build_object('email', v_email));
  RETURN jsonb_build_object('ok', true, 'email', v_email, 'nombre', yo->>'nombre', 'codigo', v_codigo);
END $function$;
